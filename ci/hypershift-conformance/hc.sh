#!/usr/bin/env bash
# Create or delete the HostedCluster for a run, with the hypershift CLI.
#
#   hc.sh create      base-domain zone preflight + zone + delegation, IAM OIDC provider,
#                     hypershift create cluster aws, wait until ready, write the handoff files
#                     (MC token kubeconfig, guest nested_kubeconfig, cluster-name)
#   hc.sh delete      hypershift destroy, then the OIDC provider and base-domain zone(s)
#                     (idempotent; works without the MC via destroy infra/iam)
#
# Names: HostedCluster/infra ID <EPH_PREFIX>-hc01, base domain <EPH_PREFIX>.hc.<pool domain>.
#   hc.sh kubeconfig  rewrite $SHARED_DIR/nested_kubeconfig and cluster-name
#
# Inputs (see lib.sh for the rest):
#   RELEASE_IMAGE                 OCP release for the HostedCluster (create; required)
#   CPO_IMAGE                     optional control-plane-operator image override
#   HCP_CONFORMANCE_PULL_SECRET    pull secret file
#   HCP_CONFORMANCE_NODE_COUNT     workers (default 3), HCP_CONFORMANCE_INSTANCE_TYPE (default m6i.xlarge)
#   HCP_CONFORMANCE_ZONES          comma-separated zones (default <region>a)
#   HCP_CONFORMANCE_HCP_SLOT       HCP slot for the control plane (default 01)
#   HCP_CONFORMANCE_DESTROY_GRACE_PERIOD  how long delete waits for the HostedCluster to be
#                                  finalized (hypershift --cluster-grace-period; default 30m)
#
# Flags match the seaplane-operator HostedCluster spec where the CLI has one; see
# docs in ci/hypershift-conformance/README.md and the spike findings.
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
hcp_conformance_require_tools aws kubectl jq oc openssl curl

NODE_COUNT="${HCP_CONFORMANCE_NODE_COUNT:-3}"
INSTANCE_TYPE="${HCP_CONFORMANCE_INSTANCE_TYPE:-m6i.xlarge}"
ZONES="${HCP_CONFORMANCE_ZONES:-${REGION}a}"
HCP_SLOT="${HCP_CONFORMANCE_HCP_SLOT:-01}"
WAIT_HC="${HCP_CONFORMANCE_HC_WAIT_SECONDS:-3600}"
# The CLI default (10m) is too short when the guest's load balancers and their network
# interfaces are slow to release; the first Prow run timed out after exactly 10m.
DESTROY_GRACE="${HCP_CONFORMANCE_DESTROY_GRACE_PERIOD:-30m}"

BASE_DOMAIN="$(hcp_conformance_base_domain)"

# Tags for resources created for this environment instance. OWNER identifies the
# instance (MC ARN @ creation time); set in hc_create.
resource_tags() {
    echo "Key=ephemeral-prefix,Value=${EPH_PREFIX}" "Key=hypershift-conformance/hc,Value=${HC_NAME}" \
        "Key=hypershift-conformance/owner,Value=${OWNER}" "Key=expiration,Value=${EXPIRATION}"
}

hc_exists() {
    hcp_conformance_kubectl -n "$HC_NAMESPACE" get hostedcluster "$HC_NAME" >/dev/null 2>&1
}


zone_owner() {
    hcp_conformance_aws route53 list-tags-for-resource --profile "$HCP_CONFORMANCE_HCP_PROFILE" \
        --resource-type hostedzone --resource-id "$1" \
        --query "ResourceTagSet.Tags[?Key=='hypershift-conformance/owner'].Value | [0]" --output text | sed 's/^None$//'
}

# Private zones HyperShift creates for a HostedCluster (reused by name if left over).
private_zone_ids() {
    local name
    for name in "${HC_NAME}.${BASE_DOMAIN}" "${HC_NAME}.hypershift.local"; do
        hcp_conformance_aws route53 list-hosted-zones-by-name --profile "$HCP_CONFORMANCE_HCP_PROFILE" --dns-name "$name" \
            --query "HostedZones[?Name=='${name}.' && Config.PrivateZone==\`true\`].Id" --output text \
            | tr '\t' '\n' | sed -e 's|/hostedzone/||' -e '/^None$/d' -e '/^$/d'
    done
}

guest_vpc_exists() {
    local vpc
    vpc="$(hcp_conformance_aws ec2 describe-vpcs --profile "$HCP_CONFORMANCE_HCP_PROFILE" \
        --filters "Name=tag-key,Values=kubernetes.io/cluster/${HC_NAME}" --query 'Vpcs[0].VpcId' --output text)" \
        || die "cannot look up the guest VPC for ${HC_NAME} (hcp account)"
    [[ -n "$vpc" && "$vpc" != "None" ]]
}

# Delete a zone in the hcp account after removing its non-apex records.
purge_and_delete_zone() {
    local zone="$1" apex changes
    apex="$(hcp_conformance_aws route53 get-hosted-zone --profile "$HCP_CONFORMANCE_HCP_PROFILE" --id "$zone" \
        --query HostedZone.Name --output text)"
    changes="$(hcp_conformance_aws route53 list-resource-record-sets --profile "$HCP_CONFORMANCE_HCP_PROFILE" \
        --hosted-zone-id "$zone" --output json | jq --arg apex "$apex" \
        '[.ResourceRecordSets[] | select(.Name != $apex or (.Type != "NS" and .Type != "SOA")) | {Action:"DELETE",ResourceRecordSet:.}]')"
    if [[ "$(jq length <<<"$changes")" -gt 0 ]]; then
        hcp_conformance_aws route53 change-resource-record-sets --profile "$HCP_CONFORMANCE_HCP_PROFILE" \
            --hosted-zone-id "$zone" --change-batch "{\"Changes\":${changes}}" >/dev/null
    fi
    hcp_conformance_aws route53 delete-hosted-zone --profile "$HCP_CONFORMANCE_HCP_PROFILE" --id "$zone" >/dev/null
    log "zone ${zone} (${apex%.}): removed"
}

# Zone preflight before create. The hypershift CLI picks the first public zone named
# --base-domain and reuses private zones by name ("Found existing public zone"), so a
# zone left by an earlier environment with the same name must not survive:
#   - zone owned by this environment instance: reuse it (resume)
#   - other owner and no guest VPC for HC_NAME: stale; remove it (with stale private zones)
#   - other owner and a guest VPC exists: in use / not cleaned up; stop
# HCP_CONFORMANCE_KEEP_STALE_ZONES=1 stops instead of removing (debugging).
preflight_zones() {
    local zone owner
    for zone in $(hcp_conformance_zone_ids "$HCP_CONFORMANCE_HCP_PROFILE" "$BASE_DOMAIN"); do
        owner="$(zone_owner "$zone")"
        [[ "$owner" != "$OWNER" ]] || continue
        if guest_vpc_exists; then
            die "base domain ${BASE_DOMAIN} is in use by ${owner:-an untagged zone} (guest VPC for ${HC_NAME} exists); run make ephemeral-hc-delete ID=${ID} first"
        fi
        [[ "${HCP_CONFORMANCE_KEEP_STALE_ZONES:-}" != "1" ]] \
            || die "stale zone ${zone} for ${BASE_DOMAIN} (owner=${owner:-untagged}); not removing (HCP_CONFORMANCE_KEEP_STALE_ZONES=1)"
        log "removing stale zone ${zone} (owner=${owner:-untagged})"
        purge_and_delete_zone "$zone"
    done
    if ! guest_vpc_exists; then
        for zone in $(private_zone_ids); do
            log "removing stale private zone ${zone}"
            purge_and_delete_zone "$zone"
        done
    fi
}

# Short negative caching for the base-domain zone. Router and Gateway API conformance tests
# create new ingress/gateway hostnames and resolve them before their records and load
# balancers are ready. With Route53's default SOA (TTL 900, minimum 86400) resolvers cache
# that NXDOMAIN/NODATA for 15 minutes (RFC 2308: min of both), longer than the tests wait.
# Sets the SOA record TTL and minimum to HCP_CONFORMANCE_SOA_NEGATIVE_TTL (default 60s).
# Idempotent.
set_soa_negative_ttl() {
    local zone="$1" ttl="${HCP_CONFORMANCE_SOA_NEGATIVE_TTL:-60}" soa value new
    soa="$(hcp_conformance_aws route53 list-resource-record-sets --profile "$HCP_CONFORMANCE_HCP_PROFILE" \
        --hosted-zone-id "$zone" --query "ResourceRecordSets[?Type=='SOA'] | [0]" --output json)"
    value="$(jq -r '.ResourceRecords[0].Value' <<<"$soa")"
    new="$(awk -v t="$ttl" '{$7=t; print}' <<<"$value")"
    [[ "$(jq -r '.TTL' <<<"$soa")" == "$ttl" && "$value" == "$new" ]] && return 0
    hcp_conformance_aws route53 change-resource-record-sets --profile "$HCP_CONFORMANCE_HCP_PROFILE" \
        --hosted-zone-id "$zone" --change-batch "$(jq -n --arg n "$(jq -r '.Name' <<<"$soa")" \
        --arg v "$new" --argjson t "$ttl" \
        '{Changes:[{Action:"UPSERT",ResourceRecordSet:{Name:$n,Type:"SOA",TTL:$t,ResourceRecords:[{Value:$v}]}}]}')" >/dev/null
    log "zone ${zone}: SOA TTL and negative-cache TTL set to ${ttl}s"
}

# Public base-domain zone in the hcp account, delegated from the env zone. Idempotent.
ensure_base_zone() {
    local zone ns
    preflight_zones
    zone="$(hcp_conformance_zone_ids "$HCP_CONFORMANCE_HCP_PROFILE" "$BASE_DOMAIN")"
    if [[ -z "$zone" ]]; then
        log "creating base-domain zone ${BASE_DOMAIN} (hcp account)"
        zone="$(hcp_conformance_aws route53 create-hosted-zone --profile "$HCP_CONFORMANCE_HCP_PROFILE" \
            --name "$BASE_DOMAIN" --caller-reference "${HC_NAME}-$(date +%s)" \
            --hosted-zone-config Comment="hypershift-conformance ${EPH_PREFIX}" --query HostedZone.Id --output text)"
        zone="${zone#/hostedzone/}"
        # shellcheck disable=SC2046  # one argument per tag
        hcp_conformance_aws route53 change-tags-for-resource --profile "$HCP_CONFORMANCE_HCP_PROFILE" \
            --resource-type hostedzone --resource-id "$zone" --add-tags $(resource_tags)
    fi
    [[ "$(wc -l <<<"$zone")" -eq 1 ]] || die "expected one public zone named ${BASE_DOMAIN}, found: ${zone//$'\n'/ }"
    set_soa_negative_ttl "$zone"
    ns="$(hcp_conformance_aws route53 get-hosted-zone --profile "$HCP_CONFORMANCE_HCP_PROFILE" --id "$zone" \
        --query DelegationSet.NameServers --output json)"
    hcp_conformance_delegation UPSERT "$BASE_DOMAIN" "$ns"
}

# IAM OIDC provider in the hcp account for the HostedCluster issuer. With
# --oidc-issuer-url the CLI only looks it up; an explicit thumbprint avoids IAM
# fetching the discovery document, which HO only uploads after the HC exists.
ensure_oidc_provider() {
    local cf="$1" issuer="https://$1/${HC_NAME}" tp tmp
    if hcp_conformance_aws iam list-open-id-connect-providers --profile "$HCP_CONFORMANCE_HCP_PROFILE" \
        --query 'OpenIDConnectProviderList[].Arn' --output text | tr '\t' '\n' | grep -q "/${cf}/${HC_NAME}$"; then
        return 0
    fi
    tmp="$(mktemp -d)"
    openssl s_client -servername "$cf" -connect "${cf}:443" -showcerts </dev/null 2>/dev/null \
        | awk -v d="$tmp" '/BEGIN CERTIFICATE/{n++} n{print > (d "/c" n ".pem")}'
    tp="$(openssl x509 -in "$(find "$tmp" -name 'c*.pem' | sort -V | tail -1)" -noout -fingerprint -sha1 \
        | cut -d= -f2 | tr -d : | tr 'A-F' 'a-f')"
    rm -rf "$tmp"
    [[ "$tp" =~ ^[0-9a-f]{40}$ ]] || die "could not compute the CloudFront thumbprint for ${cf}"
    log "creating IAM OIDC provider ${issuer} (hcp account)"
    # shellcheck disable=SC2046  # one argument per tag
    hcp_conformance_aws iam create-open-id-connect-provider --profile "$HCP_CONFORMANCE_HCP_PROFILE" \
        --url "$issuer" --client-id-list openshift sts.amazonaws.com --thumbprint-list "$tp" \
        --tags $(resource_tags) >/dev/null
}

write_handoff() {
    (umask 077; KUBECONFIG="$(hcp_conformance_mc_kubeconfig)" "$(hcp_conformance_hypershift_cli)" create kubeconfig \
        --name "$HC_NAME" --namespace "$HC_NAMESPACE" > "${HCP_CONFORMANCE_NESTED_KUBECONFIG}.tmp")
    mv "${HCP_CONFORMANCE_NESTED_KUBECONFIG}.tmp" "$HCP_CONFORMANCE_NESTED_KUBECONFIG"
    echo "$HC_NAME" > "${SHARED_DIR}/cluster-name"
}

# MC via the 12h token kubeconfig when it works (outlives the ~1h container credentials).
mck() { kubectl --kubeconfig "$(hcp_conformance_mc_kubeconfig)" "$@"; }

hc_create() {
    : "${RELEASE_IMAGE:?RELEASE_IMAGE is required}"
    OIDC_CF="$(hcp_conformance_mc_outputs | jq -r '.oidc_cloudfront_domain.value // empty')"
    HCP_ZONE="$(hcp_conformance_hcp_zone)"
    OWNER="$(hcp_conformance_owner)"
    [[ -n "$OIDC_CF" && -n "$HCP_ZONE" && -n "$OWNER" ]] \
        || die "MC ${MC_ID} outputs missing; provision with make ephemeral-provision CONFIG=MC_ONLY first"
    EXPIRATION="$(date -u -d "+${HCP_CONFORMANCE_EXPIRATION_HOURS} hours" +%Y-%m-%dT%H:%M:%SZ)"
    hcp_conformance_iam_kubeconfig
    # Fresh 12h MC token kubeconfig for the waits below and later steps (conformance, gather).
    "${HCP_CONFORMANCE_DIR}/kubeconfig.sh"
    log "HostedCluster ${HC_NAMESPACE}/${HC_NAME}: release ${RELEASE_IMAGE}, HCP zone ${HCP_ZONE}, base domain ${BASE_DOMAIN}"

    if hc_exists; then
        local deleting current
        deleting="$(mck -n "$HC_NAMESPACE" get hostedcluster "$HC_NAME" -o jsonpath='{.metadata.deletionTimestamp}')"
        [[ -z "$deleting" ]] || die "HostedCluster ${HC_NAME} is being deleted (since ${deleting}); run make ephemeral-hc-delete ID=${ID} first"
        current="$(mck -n "$HC_NAMESPACE" get hostedcluster "$HC_NAME" -o jsonpath='{.spec.release.image}')"
        if [[ "$current" != "$RELEASE_IMAGE" ]]; then
            log "WARNING: existing HostedCluster uses release ${current}, not ${RELEASE_IMAGE}; leaving it unchanged (delete it to recreate)"
        fi
        log "HostedCluster ${HC_NAMESPACE}/${HC_NAME} already exists; skipping create"
    else
        ensure_base_zone
        ensure_oidc_provider "$OIDC_CF"

        local -a extra=()
        [[ -n "${CPO_IMAGE:-}" ]] && extra+=(--control-plane-operator-image "$CPO_IMAGE")
        hcp_conformance_hs create cluster aws \
            --name "$HC_NAME" --infra-id "$HC_NAME" --namespace "$HC_NAMESPACE" \
            --region "$REGION" --zones "$ZONES" \
            --pull-secret "$(hcp_conformance_pull_secret)" \
            --release-image "$RELEASE_IMAGE" \
            --base-domain "$BASE_DOMAIN" \
            --external-dns-domain "$HCP_ZONE" \
            --endpoint-access PublicAndPrivate \
            --oidc-issuer-url "https://${OIDC_CF}/${HC_NAME}" \
            --node-selector "seaplane.io/hcp-slot=${HCP_SLOT}" \
            --etcd-storage-class gp3 \
            --node-pool-replicas "$NODE_COUNT" --instance-type "$INSTANCE_TYPE" \
            --control-plane-availability-policy SingleReplica \
            --annotations hypershift.openshift.io/pod-security-admission-label-override=privileged \
            --annotations hypershift.openshift.io/cleanup-cloud-resources=true \
            --annotations hypershift.openshift.io/skip-release-image-validation=true \
            --additional-tags "ephemeral-prefix=${EPH_PREFIX},expiration=${EXPIRATION}" \
            "${extra[@]}"
    fi

    log "waiting for HostedCluster Available (timeout ${WAIT_HC}s)"
    mck -n "$HC_NAMESPACE" wait "hostedcluster/${HC_NAME}" --for=condition=Available --timeout="${WAIT_HC}s" \
        || die "HostedCluster ${HC_NAME} not Available"
    # One HostedCluster per MC, so every NodePool in the namespace is ours.
    log "waiting for NodePool AllMachinesReady (timeout ${WAIT_HC}s)"
    mck -n "$HC_NAMESPACE" wait nodepool --all --for=condition=AllMachinesReady --timeout="${WAIT_HC}s" \
        || die "NodePool machines not ready"
    log "waiting for the OIDC discovery document"
    curl -fsS -o /dev/null --max-time 10 --retry 40 --retry-delay 15 --retry-all-errors \
        "https://${OIDC_CF}/${HC_NAME}/.well-known/openid-configuration" \
        || die "OIDC discovery document not served at https://${OIDC_CF}/${HC_NAME}"
    write_handoff
    log "waiting for guest ClusterVersion Available (timeout 3600s)"
    kubectl --kubeconfig "$HCP_CONFORMANCE_NESTED_KUBECONFIG" wait clusterversion/version \
        --for=condition=Available --timeout=3600s \
        || die "guest ClusterVersion not Available"
    log "HostedCluster ready; wrote ${HCP_CONFORMANCE_MGMT_KUBECONFIG}, ${HCP_CONFORMANCE_NESTED_KUBECONFIG} and ${SHARED_DIR}/cluster-name"
}

hc_delete() {
    local mc_ok=false
    hcp_conformance_iam_kubeconfig 2>/dev/null && hcp_conformance_kubectl --request-timeout=10s get --raw /readyz >/dev/null 2>&1 && mc_ok=true
    log "deleting HostedCluster ${HC_NAMESPACE}/${HC_NAME} (MC reachable: ${mc_ok})"

    if $mc_ok && hc_exists; then
        hcp_conformance_hs destroy cluster aws --name "$HC_NAME" --namespace "$HC_NAMESPACE" \
            --infra-id "$HC_NAME" --region "$REGION" --base-domain "$BASE_DOMAIN" \
            --destroy-cloud-resources --cluster-grace-period "$DESTROY_GRACE" \
            || log "destroy cluster reported errors"
        # The object must be gone before its guest infra, OIDC issuer and zone are removed.
        ! hc_exists || die "HostedCluster ${HC_NAMESPACE}/${HC_NAME} still exists after destroy; re-run make ephemeral-hc-delete ID=${ID}"
    else
        log "no HostedCluster object to delete (or MC unreachable)"
    fi

    # Guest infra and IAM by infra ID (covers a missing HC or an unreachable MC).
    # On failure, stop before the OIDC provider and base-domain zone: a retry of
    # destroy infra needs the zone, and the handoff files stay for debugging.
    local failed=()
    hcp_conformance_hs destroy infra aws --infra-id "$HC_NAME" --region "$REGION" \
        --base-domain "$BASE_DOMAIN" || { log "destroy infra reported errors"; failed+=(infra); }
    hcp_conformance_hs destroy iam aws --infra-id "$HC_NAME" --region "$REGION" \
        || { log "destroy iam reported errors"; failed+=(iam); }
    (( ${#failed[@]} == 0 )) || die "guest cleanup incomplete (${failed[*]}) for ${HC_NAME}; kept OIDC provider and base-domain zone, re-run hc-delete"

    local arn found=false providers
    providers="$(hcp_conformance_aws iam list-open-id-connect-providers --profile "$HCP_CONFORMANCE_HCP_PROFILE" \
        --query 'OpenIDConnectProviderList[].Arn' --output text)" || die "cannot list IAM OIDC providers (hcp account)"
    for arn in $(tr '\t' '\n' <<<"$providers" | grep "/${HC_NAME}$" || true); do
        found=true
        hcp_conformance_aws iam delete-open-id-connect-provider --profile "$HCP_CONFORMANCE_HCP_PROFILE" \
            --open-id-connect-provider-arn "$arn"
        log "OIDC provider ${arn}: removed"
    done
    $found || log "OIDC provider: not found (already removed)"

    # Delegation first: it is matched in the parent zone, so it is removed even
    # when the child zone is already gone; failures stop before the zone delete.
    if hcp_conformance_delegation_delete "$BASE_DOMAIN"; then
        log "NS delegation ${BASE_DOMAIN}: removed"
    else
        log "NS delegation ${BASE_DOMAIN}: not found"
    fi
    # Every public zone with the name: the base domain includes the env prefix, so
    # any duplicate is ours or a stale one from an earlier environment.
    local zone zones
    zones="$(hcp_conformance_zone_ids "$HCP_CONFORMANCE_HCP_PROFILE" "$BASE_DOMAIN")"
    for zone in $zones; do
        purge_and_delete_zone "$zone"
    done
    [[ -n "$zones" ]] || log "base-domain zone ${BASE_DOMAIN}: not found (already removed)"

    rm -f "$HCP_CONFORMANCE_NESTED_KUBECONFIG" "${SHARED_DIR}/cluster-name"
    log "HostedCluster ${HC_NAME} deleted"
}

case "${1:-}" in
    create) hc_create ;;
    delete) hc_delete ;;
    kubeconfig) hcp_conformance_iam_kubeconfig && write_handoff ;;
    *) die "usage: $(basename "$0") create|delete|kubeconfig" ;;
esac
