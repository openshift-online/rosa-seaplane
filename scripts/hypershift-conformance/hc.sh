#!/usr/bin/env bash
# Create or delete the HostedCluster for a run, with the hypershift CLI.
#
#   hc.sh create      base-domain zone + delegation, IAM OIDC provider, hypershift create
#                     cluster aws, wait until ready, write the handoff files
#   hc.sh delete      hypershift destroy, then the OIDC provider and base-domain zone
#                     (idempotent; works without the MC via destroy infra/iam)
#   hc.sh kubeconfig  rewrite $SHARED_DIR/nested_kubeconfig and cluster-name
#
# Inputs (see lib.sh for the rest):
#   RELEASE_IMAGE                 OCP release for the HostedCluster (create; required)
#   CPO_IMAGE                     optional control-plane-operator image override
#   HYPERSHIFT_EKS_PULL_SECRET    pull secret file
#   HYPERSHIFT_EKS_NODE_COUNT     workers (default 3), HYPERSHIFT_EKS_INSTANCE_TYPE (default m6i.xlarge)
#   HYPERSHIFT_EKS_ZONES          comma-separated zones (default <region>a)
#   HYPERSHIFT_EKS_HCP_SLOT       HCP slot for the control plane (default 01)
#
# Flags match the seaplane-operator HostedCluster spec where the CLI has one; see
# docs in ci/hypershift-conformance/README.md and the spike findings.
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
hypershift_eks_require_tools aws terraform kubectl jq oc openssl curl

NODE_COUNT="${HYPERSHIFT_EKS_NODE_COUNT:-3}"
INSTANCE_TYPE="${HYPERSHIFT_EKS_INSTANCE_TYPE:-m6i.xlarge}"
ZONES="${HYPERSHIFT_EKS_ZONES:-${REGION}a}"
HCP_SLOT="${HYPERSHIFT_EKS_HCP_SLOT:-01}"
WAIT_HC="${HYPERSHIFT_EKS_HC_WAIT_SECONDS:-3600}"

BASE_DOMAIN="$(hypershift_eks_base_domain)"

mc_outputs() {
    hypershift_eks_tf_init
    hypershift_eks_tf output -json
}

hc_exists() {
    hypershift_eks_kubectl -n "$HC_NAMESPACE" get hostedcluster "$HC_NAME" >/dev/null 2>&1
}


# Public base-domain zone in the hcp account, delegated from the env zone. Idempotent.
ensure_base_zone() {
    local zone ns
    zone="$(hypershift_eks_zone_id "$HYPERSHIFT_EKS_HCP_PROFILE" "$BASE_DOMAIN")"
    if [[ -z "$zone" ]]; then
        log "creating base-domain zone ${BASE_DOMAIN} (hcp account)"
        zone="$(hypershift_eks_aws route53 create-hosted-zone --profile "$HYPERSHIFT_EKS_HCP_PROFILE" \
            --name "$BASE_DOMAIN" --caller-reference "${HC_NAME}-$(date +%s)" \
            --hosted-zone-config Comment="hypershift-eks ${ID}" --query HostedZone.Id --output text)"
        zone="${zone#/hostedzone/}"
        hypershift_eks_aws route53 change-tags-for-resource --profile "$HYPERSHIFT_EKS_HCP_PROFILE" \
            --resource-type hostedzone --resource-id "$zone" \
            --add-tags "Key=hypershift-eks/run-id,Value=${ID}" "Key=expiration,Value=${EXPIRATION}"
    fi
    ns="$(hypershift_eks_aws route53 get-hosted-zone --profile "$HYPERSHIFT_EKS_HCP_PROFILE" --id "$zone" \
        --query DelegationSet.NameServers --output json)"
    hypershift_eks_delegation UPSERT "$BASE_DOMAIN" "$ns"
}

# IAM OIDC provider in the hcp account for the HostedCluster issuer. With
# --oidc-issuer-url the CLI only looks it up; an explicit thumbprint avoids IAM
# fetching the discovery document, which HO only uploads after the HC exists.
ensure_oidc_provider() {
    local cf="$1" issuer="https://$1/${HC_NAME}" tp tmp
    if hypershift_eks_aws iam list-open-id-connect-providers --profile "$HYPERSHIFT_EKS_HCP_PROFILE" \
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
    hypershift_eks_aws iam create-open-id-connect-provider --profile "$HYPERSHIFT_EKS_HCP_PROFILE" \
        --url "$issuer" --client-id-list openshift sts.amazonaws.com --thumbprint-list "$tp" \
        --tags "Key=hypershift-eks/run-id,Value=${ID}" "Key=expiration,Value=${EXPIRATION}" >/dev/null
}

write_handoff() {
    KUBECONFIG="$(hypershift_eks_mc_kubeconfig)" "$(hypershift_eks_hypershift_cli)" create kubeconfig \
        --name "$HC_NAME" --namespace "$HC_NAMESPACE" > "${HYPERSHIFT_EKS_NESTED_KUBECONFIG}.tmp"
    chmod 600 "${HYPERSHIFT_EKS_NESTED_KUBECONFIG}.tmp"
    mv "${HYPERSHIFT_EKS_NESTED_KUBECONFIG}.tmp" "$HYPERSHIFT_EKS_NESTED_KUBECONFIG"
    echo "$HC_NAME" > "${SHARED_DIR}/cluster-name"
}

# --- Status lines and readiness checks (MC via the token kubeconfig when possible) ---

mck() { kubectl --kubeconfig "$(hypershift_eks_mc_kubeconfig)" "$@"; }

hc_status() {
    local hc pods np machines hcp_ns="${HC_NAMESPACE}-${HC_NAME}" dns
    hc="$(mck -n "$HC_NAMESPACE" get hostedcluster "$HC_NAME" -o json 2>/dev/null || echo '{}')"
    jq -jr '
        [.status.conditions[]? | {(.type): .}] | add // {} |
        "hostedcluster: Available=\(.Available.status // "?") Progressing=\(.Progressing.status // "?")"
        + (if (.Available.status // "") != "True" and (.Available.message // "") != ""
           then " (\(.Available.message | .[0:100]))" else "" end)
    ' <<<"$hc"
    pods="$(mck -n "$hcp_ns" get pods -o json 2>/dev/null || echo '{"items":[]}')"
    jq -jr '
        (.items | length) as $t
        | ([.items[] | select(.status.phase == "Running" or .status.phase == "Succeeded")] | length) as $r
        | ([.items[] | select(
              .status.phase == "Pending"
              or ([.status.containerStatuses[]?.state.waiting.reason // empty]
                  | any(. == "CrashLoopBackOff" or . == "ImagePullBackOff" or . == "ErrImagePull")))
            | .metadata.name] | .[0:3] | join(",")) as $stuck
        | " | hcp pods \($r)/\($t)" + (if $stuck != "" then " (stuck: \($stuck))" else "" end)
    ' <<<"$pods"
    np="$(mck -n "$HC_NAMESPACE" get nodepool -o json 2>/dev/null || echo '{"items":[]}')"
    jq -jr '" | nodes \([.items[].status.replicas // 0] | add // 0)/\([.items[].spec.replicas // 0] | add // 0)"' <<<"$np"
    machines="$(mck -n "$hcp_ns" get machines.cluster.x-k8s.io -o json 2>/dev/null || echo '{"items":[]}')"
    jq -jr 'if (.items | length) > 0
            then " | machines " + ([.items[].status.phase // "Unknown"] | group_by(.) | map("\(.[0])=\(length)") | join(","))
            else "" end' <<<"$machines"
    dns="api-${HC_NAME}.${HCP_ZONE}"
    if getent hosts "$dns" >/dev/null 2>&1; then printf ' | api DNS ok'; else printf ' | api DNS pending'; fi
    echo
}

guest_status() {
    local g=(kubectl --kubeconfig "$HYPERSHIFT_EKS_NESTED_KUBECONFIG")
    "${g[@]}" get clusterversion version -o json 2>/dev/null | jq -jr '
        [.status.conditions[]? | {(.type): .}] | add // {} |
        "clusterversion: Available=\(.Available.status // "?") Progressing=\(.Progressing.status // "?")"
        + (if (.Progressing.message // "") != "" then " (\(.Progressing.message | .[0:100]))" else "" end)'
    "${g[@]}" get clusteroperators -o json 2>/dev/null | jq -jr '
        " | operators available \([.items[] | select(any(.status.conditions[]?; .type == "Available" and .status == "True"))] | length)/\(.items | length)"'
    "${g[@]}" get nodes --no-headers 2>/dev/null | awk '{t++; if ($2 ~ /^Ready/) r++} END {printf " | guest nodes ready %d/%d", r, t}'
    echo
}

hc_available() { mck -n "$HC_NAMESPACE" wait "hostedcluster/${HC_NAME}" --for=condition=Available --timeout=5s; }
# One HostedCluster per MC, so every NodePool in the namespace is ours.
nodepools_ready() { mck -n "$HC_NAMESPACE" wait nodepool --all --for=condition=AllMachinesReady --timeout=5s; }
oidc_doc_served() { curl -fsS "https://${OIDC_CF}/${HC_NAME}/.well-known/openid-configuration"; }
oidc_status() { curl -s -o /dev/null -w 'HTTP %{http_code}\n' "https://${OIDC_CF}/${HC_NAME}/.well-known/openid-configuration"; }
guest_available() {
    kubectl --kubeconfig "$HYPERSHIFT_EKS_NESTED_KUBECONFIG" wait clusterversion/version \
        --for=condition=Available --timeout=5s
}

hc_create() {
    : "${RELEASE_IMAGE:?RELEASE_IMAGE is required}"
    local outputs
    hypershift_eks_phase "MC outputs"
    outputs="$(mc_outputs)"
    OIDC_CF="$(jq -r '.oidc_cloudfront_domain.value // empty' <<<"$outputs")"
    HCP_ZONE="$(jq -r '.hcp_dns_zone_name.value // empty' <<<"$outputs")"
    [[ -n "$OIDC_CF" && -n "$HCP_ZONE" ]] || die "MC outputs missing; run hypershift-eks-mc-up first"
    EXPIRATION="$(date -u -d "+${HYPERSHIFT_EKS_EXPIRATION_HOURS} hours" +%Y-%m-%dT%H:%M:%SZ)"
    hypershift_eks_iam_kubeconfig
    log "HostedCluster ${HC_NAMESPACE}/${HC_NAME}: release ${RELEASE_IMAGE}, HCP zone ${HCP_ZONE}, base domain ${BASE_DOMAIN}"
    hypershift_eks_phase_done

    if hc_exists; then
        local deleting current
        deleting="$(mck -n "$HC_NAMESPACE" get hostedcluster "$HC_NAME" -o jsonpath='{.metadata.deletionTimestamp}')"
        [[ -z "$deleting" ]] || die "HostedCluster ${HC_NAME} is being deleted (since ${deleting}); run hypershift-eks-hc-delete first"
        current="$(mck -n "$HC_NAMESPACE" get hostedcluster "$HC_NAME" -o jsonpath='{.spec.release.image}')"
        if [[ "$current" != "$RELEASE_IMAGE" ]]; then
            log "WARNING: existing HostedCluster uses release ${current}, not ${RELEASE_IMAGE}; leaving it unchanged (delete it to recreate)"
        fi
        log "HostedCluster ${HC_NAMESPACE}/${HC_NAME} already exists; skipping create"
    else
        hypershift_eks_phase "base-domain zone and OIDC provider"
        ensure_base_zone
        ensure_oidc_provider "$OIDC_CF"
        hypershift_eks_phase_done

        hypershift_eks_phase "hypershift create cluster aws"
        local -a extra=()
        [[ -n "${CPO_IMAGE:-}" ]] && extra+=(--control-plane-operator-image "$CPO_IMAGE")
        hypershift_eks_hs create cluster aws \
            --name "$HC_NAME" --infra-id "$HC_NAME" --namespace "$HC_NAMESPACE" \
            --region "$REGION" --zones "$ZONES" \
            --pull-secret "$(hypershift_eks_pull_secret)" \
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
            --additional-tags "hypershift-eks/run-id=${ID},expiration=${EXPIRATION}" \
            "${extra[@]}"
        hypershift_eks_phase_done
    fi

    hypershift_eks_phase "control plane (HostedCluster Available)"
    hypershift_eks_wait_progress "$WAIT_HC" "control plane" hc_available hc_status
    hypershift_eks_phase_done

    hypershift_eks_phase "workers (NodePool AllMachinesReady)"
    hypershift_eks_wait_progress "$WAIT_HC" "workers" nodepools_ready hc_status
    hypershift_eks_phase_done

    hypershift_eks_phase "OIDC discovery document"
    hypershift_eks_wait_progress 600 "OIDC discovery" oidc_doc_served oidc_status
    hypershift_eks_phase_done

    hypershift_eks_phase "guest cluster (ClusterVersion Available)"
    write_handoff
    hypershift_eks_wait_progress 3600 "guest cluster" guest_available guest_status
    hypershift_eks_phase_done

    log "status: $(hc_status)"
    log "status: $(guest_status)"
    log "HostedCluster ready; wrote ${HYPERSHIFT_EKS_NESTED_KUBECONFIG} and ${SHARED_DIR}/cluster-name"
    hypershift_eks_timing_summary "hc-create"
}

hc_delete() {
    local mc_ok=false
    hypershift_eks_iam_kubeconfig 2>/dev/null && hypershift_eks_kubectl get --raw /readyz >/dev/null 2>&1 && mc_ok=true
    log "deleting HostedCluster ${HC_NAMESPACE}/${HC_NAME} (MC reachable: ${mc_ok})"

    hypershift_eks_phase "destroy HostedCluster"
    if $mc_ok && hc_exists; then
        hypershift_eks_hs destroy cluster aws --name "$HC_NAME" --namespace "$HC_NAMESPACE" \
            --infra-id "$HC_NAME" --region "$REGION" --base-domain "$BASE_DOMAIN" \
            --destroy-cloud-resources || log "destroy cluster failed; falling back to destroy infra/iam"
    else
        log "no HostedCluster object to delete (or MC unreachable)"
    fi
    hypershift_eks_phase_done

    # Guest infra and IAM by infra ID (covers a missing HC or an unreachable MC).
    # On failure, stop before the OIDC provider and base-domain zone: a retry of
    # destroy infra needs the zone, and the handoff files stay for debugging.
    local failed=()
    hypershift_eks_phase "destroy guest infra and IAM"
    hypershift_eks_hs destroy infra aws --infra-id "$HC_NAME" --region "$REGION" \
        --base-domain "$BASE_DOMAIN" || { log "destroy infra reported errors"; failed+=(infra); }
    hypershift_eks_hs destroy iam aws --infra-id "$HC_NAME" --region "$REGION" \
        || { log "destroy iam reported errors"; failed+=(iam); }
    hypershift_eks_phase_done
    (( ${#failed[@]} == 0 )) || die "guest cleanup incomplete (${failed[*]}) for ${HC_NAME}; kept OIDC provider and base-domain zone, re-run hc-delete"

    hypershift_eks_phase "OIDC provider and base-domain zone"
    local arn found=false
    for arn in $(hypershift_eks_aws iam list-open-id-connect-providers --profile "$HYPERSHIFT_EKS_HCP_PROFILE" \
        --query 'OpenIDConnectProviderList[].Arn' --output text | tr '\t' '\n' | grep "/${HC_NAME}$" || true); do
        found=true
        hypershift_eks_aws iam delete-open-id-connect-provider --profile "$HYPERSHIFT_EKS_HCP_PROFILE" \
            --open-id-connect-provider-arn "$arn"
        log "OIDC provider ${arn}: removed"
    done
    $found || log "OIDC provider: not found (already removed)"

    # Delegation first: it is matched in the parent zone, so it is removed even
    # when the child zone is already gone; failures stop before the zone delete.
    if hypershift_eks_delegation_delete "$BASE_DOMAIN"; then
        log "NS delegation ${BASE_DOMAIN}: removed"
    else
        log "NS delegation ${BASE_DOMAIN}: not found"
    fi
    local zone changes
    zone="$(hypershift_eks_zone_id "$HYPERSHIFT_EKS_HCP_PROFILE" "$BASE_DOMAIN")"
    if [[ -n "$zone" ]]; then
        changes="$(hypershift_eks_aws route53 list-resource-record-sets --profile "$HYPERSHIFT_EKS_HCP_PROFILE" \
            --hosted-zone-id "$zone" --output json | jq --arg apex "${BASE_DOMAIN}." \
            '[.ResourceRecordSets[] | select(.Name != $apex or (.Type != "NS" and .Type != "SOA")) | {Action:"DELETE",ResourceRecordSet:.}]')"
        if [[ "$(jq length <<<"$changes")" -gt 0 ]]; then
            hypershift_eks_aws route53 change-resource-record-sets --profile "$HYPERSHIFT_EKS_HCP_PROFILE" \
                --hosted-zone-id "$zone" --change-batch "{\"Changes\":${changes}}" >/dev/null
            log "base-domain zone: removed $(jq length <<<"$changes") leftover record set(s)"
        fi
        hypershift_eks_aws route53 delete-hosted-zone --profile "$HYPERSHIFT_EKS_HCP_PROFILE" --id "$zone" >/dev/null
        log "base-domain zone ${BASE_DOMAIN}: removed"
    else
        log "base-domain zone ${BASE_DOMAIN}: not found (already removed)"
    fi
    hypershift_eks_phase_done

    rm -f "$HYPERSHIFT_EKS_NESTED_KUBECONFIG" "${SHARED_DIR}/cluster-name"
    log "HostedCluster ${HC_NAME} deleted"
    hypershift_eks_timing_summary "hc-delete"
}

case "${1:-}" in
    create) hc_create ;;
    delete) hc_delete ;;
    kubeconfig) hypershift_eks_iam_kubeconfig && write_handoff ;;
    *) die "usage: $(basename "$0") create|delete|kubeconfig" ;;
esac
