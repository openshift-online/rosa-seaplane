#!/usr/bin/env bash
# Shared helpers for the HyperShift conformance scripts (sourced, not executed).
#
# They run against an ephemeral environment provisioned with
# HYPERSHIFT_CONFORMANCE=true (make ephemeral-provision), normally through
# `make ephemeral-hc-eks-*` (scripts/dev/ephemeral-env.sh hc-eks), which runs them
# in the CI image with the pool's credentials. See ci/hypershift-conformance/README.md.
#
# Inputs (environment):
#   EPH_PREFIX            ephemeral prefix, eph-<HCP_CONFORMANCE_PREFIX>-<ID>: set by
#                         ephemeral-env.sh from .ephemeral-envs; in CI read from
#                         $SHARED_DIR/eph-prefix (written by the provision step)
#   ID                    environment ID (default: the last segment of EPH_PREFIX)
#   REGION                AWS region (default us-east-1)
#   SHARED_DIR            small handoff files: kubeconfigs, cluster-name
#                         (default .hypershift-conformance/<ID>)
#   ARTIFACT_DIR          artifacts dir (default $SHARED_DIR/artifacts)
#   HCP_CONFORMANCE_WORK_DIR  large files: extracted CLIs, recorded EBS volumes
#                         (default .hypershift-conformance/.work/<ID>; never in SHARED_DIR,
#                         which is a size-limited secret in Prow)
#   HCP_CONFORMANCE_PULL_SECRET  pull secret file (image extraction, HostedCluster)
#   HC_NAME               HostedCluster name and infra ID (default <EPH_PREFIX>-hc01)
#   HCP_CONFORMANCE_{MC,HCP,CONTROL,RC}_PROFILE  AWS profiles for the MC, hcp (customer),
#                         control and RC accounts (default rrp-mc, rrp-customer,
#                         rrp-central, rrp-rc: the names ephemeral-env.sh and Prow use)

set -euo pipefail

HCP_CONFORMANCE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HCP_CONFORMANCE_ROOT="$(cd "${HCP_CONFORMANCE_DIR}/../.." && pwd)"

log() { echo "[hcp-conformance${ID:+ ${ID}}] $*" >&2; }
die() { log "ERROR: $*"; exit 1; }

hcp_conformance_require_tools() {
    local t
    for t in "$@"; do
        command -v "$t" >/dev/null 2>&1 || die "required tool not found: $t"
    done
}

if [[ -z "${EPH_PREFIX:-}" && -n "${SHARED_DIR:-}" && -s "${SHARED_DIR}/eph-prefix" ]]; then
    EPH_PREFIX="$(<"${SHARED_DIR}/eph-prefix")"
fi
: "${EPH_PREFIX:?EPH_PREFIX is required (eph-<prefix>-<ID>; run through make ephemeral-hc-eks-* or set SHARED_DIR)}"
ID="${ID:-${EPH_PREFIX##*-}}"

REGION="${REGION:-us-east-1}"
# Names follow the ephemeral environment (render.py cluster_naming defaults).
MC_ID="${EPH_PREFIX}-mc01"
RC_ID="${EPH_PREFIX}-regional"

HCP_CONFORMANCE_MC_PROFILE="${HCP_CONFORMANCE_MC_PROFILE:-rrp-mc}"
HCP_CONFORMANCE_HCP_PROFILE="${HCP_CONFORMANCE_HCP_PROFILE:-rrp-customer}"
HCP_CONFORMANCE_CONTROL_PROFILE="${HCP_CONFORMANCE_CONTROL_PROFILE:-rrp-central}"
HCP_CONFORMANCE_RC_PROFILE="${HCP_CONFORMANCE_RC_PROFILE:-rrp-rc}"
HCP_CONFORMANCE_EXPIRATION_HOURS="${HCP_CONFORMANCE_EXPIRATION_HOURS:-12}"

SHARED_DIR="${SHARED_DIR:-${HCP_CONFORMANCE_ROOT}/.hypershift-conformance/${ID}}"
ARTIFACT_DIR="${ARTIFACT_DIR:-${SHARED_DIR}/artifacts}"
HCP_CONFORMANCE_WORK_DIR="${HCP_CONFORMANCE_WORK_DIR:-${HCP_CONFORMANCE_ROOT}/.hypershift-conformance/.work/${ID}}"
HCP_CONFORMANCE_BIN_DIR="${HCP_CONFORMANCE_WORK_DIR}/bin"
mkdir -p "$SHARED_DIR" "$ARTIFACT_DIR" "$HCP_CONFORMANCE_BIN_DIR"

HC_NAME="${HC_NAME:-${EPH_PREFIX}-hc01}"
HC_NAMESPACE="${HC_NAMESPACE:-clusters}"

# shellcheck disable=SC2034  # used by the scripts that source this file
HCP_CONFORMANCE_IAM_KUBECONFIG="${SHARED_DIR}/mc-iam.kubeconfig"   # local/admin use, exec plugin
# shellcheck disable=SC2034  # used by the scripts that source this file
HCP_CONFORMANCE_MGMT_KUBECONFIG="${SHARED_DIR}/mgmt_kubeconfig"    # CI handoff, bearer token
# shellcheck disable=SC2034  # used by the scripts that source this file
HCP_CONFORMANCE_NESTED_KUBECONFIG="${SHARED_DIR}/nested_kubeconfig" # CI handoff, guest admin

hcp_conformance_aws() { aws --region "$REGION" --no-cli-pager "$@"; }

hcp_conformance_account_id() {
    hcp_conformance_aws sts get-caller-identity --profile "$1" --query Account --output text
}

# Terraform outputs (JSON) of the MC or RC pipeline, read straight from their
# remote state (no terraform init): <profile> <state key>.
hcp_conformance_state_outputs() {
    local profile="$1" key="$2" account bucket
    account="$(hcp_conformance_account_id "$profile")" || die "cannot resolve the AWS account for profile ${profile} (credentials expired?)"
    bucket="terraform-state-${account}-${REGION}"
    hcp_conformance_aws s3 cp --profile "$profile" "s3://${bucket}/${key}" - 2>/dev/null | jq '.outputs // {}' \
        || die "cannot read Terraform state s3://${bucket}/${key}; is ${EPH_PREFIX} provisioned?"
}
hcp_conformance_mc_outputs() { hcp_conformance_state_outputs "$HCP_CONFORMANCE_MC_PROFILE" "management-cluster/${MC_ID}.tfstate"; }
hcp_conformance_rc_outputs() { hcp_conformance_state_outputs "$HCP_CONFORMANCE_RC_PROFILE" "regional-cluster/${RC_ID}.tfstate"; }

# RC regional zone name (<deployment_name>.<pool domain>, in the RC account).
hcp_conformance_regional_zone() {
    local zone_id name
    zone_id="$(hcp_conformance_rc_outputs | jq -r '.regional_hosted_zone_id.value // empty')"
    [[ -n "$zone_id" ]] || die "RC output regional_hosted_zone_id missing for ${RC_ID}"
    name="$(hcp_conformance_aws route53 get-hosted-zone --profile "$HCP_CONFORMANCE_RC_PROFILE" --id "$zone_id" \
        --query HostedZone.Name --output text)" || die "cannot read the RC regional zone ${zone_id}"
    name="${name%.}"
    [[ "$name" == *.*.* ]] || die "unexpected RC regional zone name: '${name}'"
    echo "$name"
}

# Zone shard 0 under the regional zone: the HCP service DNS zone that the MC's
# external-dns manages (through the RC dns-zone-operator role).
hcp_conformance_hcp_zone() { local z; z="$(hcp_conformance_regional_zone)" || exit 1; echo "0.${z}"; }

# Pool DNS domain (environment zone in the control account), e.g. eph-ci0.rosa.devshift.org.
hcp_conformance_pool_domain() { local z; z="$(hcp_conformance_regional_zone)" || exit 1; echo "${z#*.}"; }

# Owner of zones created for this environment instance: the MC cluster ARN and
# creation time, so a re-provisioned environment with the same ID is a different owner.
hcp_conformance_owner() {
    hcp_conformance_aws eks describe-cluster --profile "$HCP_CONFORMANCE_MC_PROFILE" --name "$MC_ID" \
        --query 'cluster.[arn,createdAt]' --output text | tr '\t' '@'
}

# IAM (exec-plugin) kubeconfig for the MC; the caller gets an EKS access entry.
hcp_conformance_iam_kubeconfig() {
    local caller role role_arn
    caller="$(hcp_conformance_aws sts get-caller-identity --profile "$HCP_CONFORMANCE_MC_PROFILE" --query Arn --output text)" || return 1
    if [[ "$caller" == *":assumed-role/"* ]]; then
        role="${caller#*:assumed-role/}"; role="${role%%/*}"
        role_arn="$(hcp_conformance_aws iam get-role --profile "$HCP_CONFORMANCE_MC_PROFILE" --role-name "$role" --query Role.Arn --output text)" || return 1
    else
        role_arn="$caller"
    fi
    if ! hcp_conformance_aws eks describe-access-entry --profile "$HCP_CONFORMANCE_MC_PROFILE" \
        --cluster-name "$MC_ID" --principal-arn "$role_arn" >/dev/null 2>&1; then
        log "creating EKS access entry for ${role_arn}"
        hcp_conformance_aws eks create-access-entry --profile "$HCP_CONFORMANCE_MC_PROFILE" \
            --cluster-name "$MC_ID" --principal-arn "$role_arn" >/dev/null || return 1
    fi
    hcp_conformance_aws eks associate-access-policy --profile "$HCP_CONFORMANCE_MC_PROFILE" \
        --cluster-name "$MC_ID" --principal-arn "$role_arn" \
        --policy-arn arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy \
        --access-scope type=cluster >/dev/null || return 1
    hcp_conformance_aws eks update-kubeconfig --profile "$HCP_CONFORMANCE_MC_PROFILE" --name "$MC_ID" \
        --kubeconfig "$HCP_CONFORMANCE_IAM_KUBECONFIG" >/dev/null || return 1
}

hcp_conformance_kubectl() { kubectl --kubeconfig "$HCP_CONFORMANCE_IAM_KUBECONFIG" "$@"; }

# Wait until a command succeeds or the timeout (seconds) expires.
hcp_conformance_wait() {
    local timeout="$1" interval="$2" what="$3"; shift 3
    local deadline=$((SECONDS + timeout))
    until "$@" >/dev/null 2>&1; do
        (( SECONDS < deadline )) || die "timed out after ${timeout}s waiting for ${what}"
        sleep "$interval"
    done
    log "${what}: ready"
}

# --- Progress reporting -------------------------------------------------------

hcp_conformance_fmt_duration() { printf '%dm%02ds' $(( $1 / 60 )) $(( $1 % 60 )); }

HCP_CONFORMANCE_TIMING_NAMES=()
HCP_CONFORMANCE_TIMING_SECONDS=()
_HCP_CONFORMANCE_CMD_START=$SECONDS

# Start/end a named phase; durations are collected for the summary.
hcp_conformance_phase() {
    _HCP_CONFORMANCE_PHASE="$1"
    _HCP_CONFORMANCE_PHASE_START=$SECONDS
    log "==> $1"
}
hcp_conformance_phase_done() {
    local d=$(( SECONDS - _HCP_CONFORMANCE_PHASE_START ))
    HCP_CONFORMANCE_TIMING_NAMES+=("$_HCP_CONFORMANCE_PHASE")
    HCP_CONFORMANCE_TIMING_SECONDS+=("$d")
    log "<== ${_HCP_CONFORMANCE_PHASE}: done in $(hcp_conformance_fmt_duration "$d")"
}

# Timing table for the phases of this command, e.g.:
#   hc-create timing
#     PHASE                                     DURATION
#     control plane (HostedCluster Available)    11m48s
#     TOTAL                                      38m42s
hcp_conformance_timing_summary() {
    local i width=5 total=$(( SECONDS - _HCP_CONFORMANCE_CMD_START )) line
    for i in "${!HCP_CONFORMANCE_TIMING_NAMES[@]}"; do
        (( ${#HCP_CONFORMANCE_TIMING_NAMES[i]} > width )) && width=${#HCP_CONFORMANCE_TIMING_NAMES[i]}
    done
    line="$(printf '%*s' $(( width + 12 )) '' | tr ' ' '-')"
    log "$1 timing"
    log "  $(printf "%-${width}s  %8s" PHASE DURATION)"
    log "  ${line}"
    for i in "${!HCP_CONFORMANCE_TIMING_NAMES[@]}"; do
        log "  $(printf "%-${width}s  %8s" "${HCP_CONFORMANCE_TIMING_NAMES[i]}" \
            "$(hcp_conformance_fmt_duration "${HCP_CONFORMANCE_TIMING_SECONDS[i]}")")"
    done
    log "  ${line}"
    log "  $(printf "%-${width}s  %8s" TOTAL "$(hcp_conformance_fmt_duration "$total")")"
}

# Token kubeconfig for the MC ($HCP_CONFORMANCE_MGMT_KUBECONFIG): (re)written by
# kubeconfig.sh when missing or no longer working (12h token).
hcp_conformance_ensure_mgmt_kubeconfig() {
    if [[ -s "$HCP_CONFORMANCE_MGMT_KUBECONFIG" ]] && \
        kubectl --request-timeout=10s --kubeconfig "$HCP_CONFORMANCE_MGMT_KUBECONFIG" get --raw /readyz >/dev/null 2>&1; then
        return 0
    fi
    "${HCP_CONFORMANCE_DIR}/kubeconfig.sh"
}

# MC kubeconfig for status/long waits: the 12h token kubeconfig when it works
# (survives the ~1h container credentials), else the IAM kubeconfig.
hcp_conformance_mc_kubeconfig() {
    if [[ -s "$HCP_CONFORMANCE_MGMT_KUBECONFIG" ]] && \
        kubectl --request-timeout=10s --kubeconfig "$HCP_CONFORMANCE_MGMT_KUBECONFIG" get --raw /readyz >/dev/null 2>&1; then
        echo "$HCP_CONFORMANCE_MGMT_KUBECONFIG"
    else
        echo "$HCP_CONFORMANCE_IAM_KUBECONFIG"
    fi
}

# Wait until <check> succeeds, printing "<status>" every HCP_CONFORMANCE_STATUS_INTERVAL
# seconds (default 60). <check> and <status> are function names.
#   hcp_conformance_wait_progress <timeout-seconds> <what> <check> <status>
hcp_conformance_wait_progress() {
    local timeout="$1" what="$2" check="$3" status="$4"
    local start=$SECONDS deadline=$(( SECONDS + timeout )) next=$SECONDS line=""
    local interval="${HCP_CONFORMANCE_STATUS_INTERVAL:-60}"
    until "$check" >/dev/null 2>&1; do
        if (( SECONDS >= next )); then
            line="$("$status" 2>/dev/null || true)"
            log "[$(hcp_conformance_fmt_duration $(( SECONDS - start )))] ${what}: ${line:-status unavailable}"
            next=$(( SECONDS + interval ))
        fi
        if (( SECONDS >= deadline )); then
            die "timed out after $(hcp_conformance_fmt_duration "$timeout") waiting for ${what}; last status: ${line:-n/a}"
        fi
        sleep 15
    done
    log "${what}: ready after $(hcp_conformance_fmt_duration $(( SECONDS - start )))"
}

hcp_conformance_pull_secret() {
    local ps="${HCP_CONFORMANCE_PULL_SECRET:-}"
    [[ -n "$ps" && -r "$ps" ]] || die "HCP_CONFORMANCE_PULL_SECRET must point to a readable pull secret file"
    echo "$ps"
}

# Guest base domain (public zone in the hcp account), delegated from the pool's
# environment zone. Includes the env prefix, so it is unique per live environment.
hcp_conformance_base_domain() { local d; d="$(hcp_conformance_pool_domain)" || exit 1; echo "${EPH_PREFIX}.hc.${d}"; }

# IDs of all public zones with this exact name in the given profile's account (one
# per line). Route53 allows duplicates, so callers must not assume a single match.
hcp_conformance_zone_ids() {
    local profile="$1" name="$2"
    hcp_conformance_aws route53 list-hosted-zones-by-name --profile "$profile" --dns-name "$name" \
        --query "HostedZones[?Name=='${name}.' && Config.PrivateZone==\`false\`].Id" --output text \
        | tr '\t' '\n' | sed -e 's|/hostedzone/||' -e '/^None$/d' -e '/^$/d'
}

# Environment (parent) zone ID in the control account.
hcp_conformance_env_zone() {
    local env_domain env_zone
    env_domain="$(hcp_conformance_pool_domain)" || exit 1
    env_zone="$(hcp_conformance_zone_ids "$HCP_CONFORMANCE_CONTROL_PROFILE" "$env_domain" | head -n1)"
    [[ -n "$env_zone" ]] || die "environment zone ${env_domain} not found in the control account"
    echo "$env_zone"
}

# Upsert or delete the NS delegation for $2 (zone $3's name servers) in the env zone.
hcp_conformance_delegation() {
    local action="$1" name="$2" ns_json="$3" env_zone
    env_zone="$(hcp_conformance_env_zone)"
    hcp_conformance_aws route53 change-resource-record-sets --profile "$HCP_CONFORMANCE_CONTROL_PROFILE" \
        --hosted-zone-id "$env_zone" --change-batch "$(jq -n --arg a "$action" --arg n "$name" --argjson ns "$ns_json" \
        '{Changes:[{Action:$a,ResourceRecordSet:{Name:$n,Type:"NS",TTL:300,ResourceRecords:[$ns[]|{Value:.}]}}]}')" >/dev/null
}

# Delete the NS delegation for a name from the environment zone. Returns 1 when
# no delegation exists; any other failure is fatal, so callers stop before
# deleting the child zone whose nameservers a retry would need.
hcp_conformance_delegation_delete() {
    local name="$1" env_zone rrset
    env_zone="$(hcp_conformance_env_zone)"
    rrset="$(hcp_conformance_aws route53 list-resource-record-sets --profile "$HCP_CONFORMANCE_CONTROL_PROFILE" \
        --hosted-zone-id "$env_zone" --start-record-name "$name" --start-record-type NS --max-items 1 \
        --output json | jq -c --arg n "${name}." '[.ResourceRecordSets[] | select(.Name == $n and .Type == "NS")][0] // empty')" \
        || die "cannot read the NS delegation for ${name}"
    [[ -n "$rrset" ]] || return 1
    hcp_conformance_aws route53 change-resource-record-sets --profile "$HCP_CONFORMANCE_CONTROL_PROFILE" \
        --hosted-zone-id "$env_zone" --change-batch "$(jq -n --argjson r "$rrset" '{Changes:[{Action:"DELETE",ResourceRecordSet:$r}]}')" \
        >/dev/null || die "cannot delete the NS delegation for ${name}"
}

# HyperShift operator image: running on the MC, else HO_IMAGE, else the chart value.
hcp_conformance_ho_image() {
    local img=""
    img="$(hcp_conformance_kubectl --request-timeout=10s -n hypershift get deploy operator \
        -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || true)"
    [[ -n "$img" ]] || img="${HO_IMAGE:-}"
    [[ -n "$img" ]] || img="$(awk '/^  hypershift:/{f=1} f && /image:/{print $2; exit}' \
        "${HCP_CONFORMANCE_ROOT}/argocd/config/management-cluster/hypershift/values.yaml")"
    [[ -n "$img" ]] || die "cannot determine the HyperShift operator image"
    echo "$img"
}

# hypershift CLI extracted from the operator image (versions match). Prints its path.
# Cached per operator image, so a re-provisioned env with another HO_IMAGE gets its own CLI.
hcp_conformance_hypershift_cli() {
    local img dir cli
    img="$(hcp_conformance_ho_image)" || exit 1
    dir="${HCP_CONFORMANCE_BIN_DIR}/hypershift-$(sha256sum <<<"$img" | cut -c1-16)"
    cli="${dir}/hypershift"
    if [[ ! -x "$cli" ]]; then
        log "extracting hypershift CLI from ${img}"
        mkdir -p "$dir"
        oc image extract "$img" --path "/usr/bin/hypershift:${dir}" \
            --registry-config "$(hcp_conformance_pull_secret)" --confirm >/dev/null
        chmod +x "$cli"
    fi
    echo "$cli"
}

# hypershift CLI against the MC (IAM kubeconfig) with hcp-account credentials.
# The CLI uses AWS_SHARED_CREDENTIALS_FILE, when set, as its only shared config
# and credentials file (ignoring AWS_CONFIG_FILE) and drops config load errors,
# which then surface as "Missing Region". Point it at the file holding the
# profiles so container (/dev/null credentials file), local and Prow runs behave
# the same.
hcp_conformance_hs() {
    local cli profiles_file="${AWS_CONFIG_FILE:-${AWS_SHARED_CREDENTIALS_FILE:-}}"
    cli="$(hcp_conformance_hypershift_cli)"
    if [[ -n "$profiles_file" ]]; then
        AWS_SHARED_CREDENTIALS_FILE="$profiles_file" AWS_PROFILE="$HCP_CONFORMANCE_HCP_PROFILE" \
            AWS_REGION="$REGION" AWS_DEFAULT_REGION="$REGION" \
            KUBECONFIG="$HCP_CONFORMANCE_IAM_KUBECONFIG" "$cli" "$@"
    else
        AWS_PROFILE="$HCP_CONFORMANCE_HCP_PROFILE" AWS_REGION="$REGION" AWS_DEFAULT_REGION="$REGION" \
            KUBECONFIG="$HCP_CONFORMANCE_IAM_KUBECONFIG" "$cli" "$@"
    fi
}
