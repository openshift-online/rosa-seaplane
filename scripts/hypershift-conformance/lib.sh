#!/usr/bin/env bash
# Shared helpers for the hypershift-conformance profile (sourced, not executed).
#
# Inputs (environment):
#   ID                    run ID, 1-8 lowercase letters/digits (required)
#   REGION                AWS region (default us-east-1)
#   REPO, BRANCH          git repo (owner/name) and branch ArgoCD syncs from
#                         (default openshift-online/rosa-seaplane, main)
#   SHARED_DIR            small handoff files: kubeconfigs, cluster-name (default .hypershift-eks/<ID>)
#   ARTIFACT_DIR          artifacts dir (default $SHARED_DIR/artifacts)
#   HYPERSHIFT_EKS_WORK_DIR  large per-run files: terraform data, extracted CLIs
#                         (default .hypershift-eks/.work/<ID>; never in SHARED_DIR, which is
#                         a size-limited secret in Prow)
#   HYPERSHIFT_EKS_PULL_SECRET  pull secret file (image extraction, HostedCluster)
#   HC_NAME               HostedCluster name and infra ID (default hypershift-eks-<ID>)
#   HYPERSHIFT_EKS_MC_PROFILE        AWS profile for the MC account      (default rrp-mc)
#   HYPERSHIFT_EKS_HCP_PROFILE       AWS profile for the hcp account     (default rrp-customer)
#   HYPERSHIFT_EKS_CONTROL_PROFILE   AWS profile for the control account (default rrp-central)
#   HYPERSHIFT_EKS_RC_PROFILE        AWS profile holding /infra/<region>/ou-path in SSM (default rrp-rc)
#   HYPERSHIFT_EKS_MC_OU_PATH        explicit MC OU path (skips the SSM lookup)
#   HYPERSHIFT_EKS_PUBLIC_ACCESS_CIDRS  JSON list for the public EKS endpoint (default ["0.0.0.0/0"])
#   HYPERSHIFT_EKS_EXPIRATION_HOURS  hours until the janitor may delete the run (default 12)
#   HO_IMAGE              optional HyperShift operator image override

set -euo pipefail

HYPERSHIFT_EKS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HYPERSHIFT_EKS_ROOT="$(cd "${HYPERSHIFT_EKS_DIR}/../.." && pwd)"
HYPERSHIFT_EKS_ENV="hypershift-conformance"

log() { echo "[hypershift-eks${ID:+ ${ID}}] $*" >&2; }
die() { log "ERROR: $*"; exit 1; }

hypershift_eks_require_tools() {
    local t
    for t in "$@"; do
        command -v "$t" >/dev/null 2>&1 || die "required tool not found: $t"
    done
}

: "${ID:?ID is required (1-8 lowercase letters or digits)}"
[[ "$ID" =~ ^[a-z0-9]{1,8}$ ]] || die "ID must be 1-8 lowercase letters or digits, got '${ID}'"

REGION="${REGION:-us-east-1}"
MC_ID="hypershift-eks-${ID}"

REPO="${REPO:-openshift-online/rosa-seaplane}"
BRANCH="${BRANCH:-main}"
REPOSITORY_URL="https://github.com/${REPO}"
REPOSITORY_BRANCH="${BRANCH}"

HYPERSHIFT_EKS_MC_PROFILE="${HYPERSHIFT_EKS_MC_PROFILE:-rrp-mc}"
HYPERSHIFT_EKS_HCP_PROFILE="${HYPERSHIFT_EKS_HCP_PROFILE:-rrp-customer}"
HYPERSHIFT_EKS_CONTROL_PROFILE="${HYPERSHIFT_EKS_CONTROL_PROFILE:-rrp-central}"
HYPERSHIFT_EKS_RC_PROFILE="${HYPERSHIFT_EKS_RC_PROFILE:-rrp-rc}"
HYPERSHIFT_EKS_EXPIRATION_HOURS="${HYPERSHIFT_EKS_EXPIRATION_HOURS:-12}"

SHARED_DIR="${SHARED_DIR:-${HYPERSHIFT_EKS_ROOT}/.hypershift-eks/${ID}}"
ARTIFACT_DIR="${ARTIFACT_DIR:-${SHARED_DIR}/artifacts}"
HYPERSHIFT_EKS_WORK_DIR="${HYPERSHIFT_EKS_WORK_DIR:-${HYPERSHIFT_EKS_ROOT}/.hypershift-eks/.work/${ID}}"
HYPERSHIFT_EKS_BIN_DIR="${HYPERSHIFT_EKS_WORK_DIR}/bin"
mkdir -p "$SHARED_DIR" "$ARTIFACT_DIR" "$HYPERSHIFT_EKS_BIN_DIR"

HC_NAME="${HC_NAME:-${MC_ID}}"
HC_NAMESPACE="${HC_NAMESPACE:-clusters}"

HYPERSHIFT_EKS_TF_DIR="${HYPERSHIFT_EKS_ROOT}/terraform/config/${HYPERSHIFT_EKS_ENV}/management"
HYPERSHIFT_EKS_DEPLOY_DIR="${HYPERSHIFT_EKS_ROOT}/deploy/${HYPERSHIFT_EKS_ENV}/${REGION}"
HYPERSHIFT_EKS_MC_INPUTS="${HYPERSHIFT_EKS_DEPLOY_DIR}/pipeline-management-cluster-mc01-inputs/terraform.json"
HYPERSHIFT_EKS_PROVISIONER_INPUTS="${HYPERSHIFT_EKS_DEPLOY_DIR}/pipeline-provisioner-inputs/management-cluster-mc01.json"
HYPERSHIFT_EKS_MC_VALUES="${HYPERSHIFT_EKS_DEPLOY_DIR}/argocd-values-management-cluster.yaml"

# Per-run Terraform data dir: no cached backends from other roots or runs.
export TF_DATA_DIR="${HYPERSHIFT_EKS_WORK_DIR}/terraform"
export TF_IN_AUTOMATION=1

# shellcheck disable=SC2034  # used by the scripts that source this file
HYPERSHIFT_EKS_IAM_KUBECONFIG="${SHARED_DIR}/mc-iam.kubeconfig"   # local/admin use, exec plugin
# shellcheck disable=SC2034  # used by the scripts that source this file
HYPERSHIFT_EKS_MGMT_KUBECONFIG="${SHARED_DIR}/mgmt_kubeconfig"    # CI handoff, bearer token
# shellcheck disable=SC2034  # used by the scripts that source this file
HYPERSHIFT_EKS_NESTED_KUBECONFIG="${SHARED_DIR}/nested_kubeconfig" # CI handoff, guest admin

hypershift_eks_aws() { aws --region "$REGION" --no-cli-pager "$@"; }

hypershift_eks_account_id() {
    hypershift_eks_aws sts get-caller-identity --profile "$1" --query Account --output text
}

hypershift_eks_state_bucket() { echo "terraform-state-$(hypershift_eks_account_id "$HYPERSHIFT_EKS_MC_PROFILE")-${REGION}"; }
hypershift_eks_state_key() { echo "${HYPERSHIFT_EKS_ENV}/${ID}.tfstate"; }

# True when this run has Terraform state, false when S3 reports it absent (404).
# Other errors (credentials, access, network) are fatal: treating them as "no
# state" would make mc-down skip a cluster that still exists.
hypershift_eks_state_exists() {
    local bucket err
    bucket="$(hypershift_eks_state_bucket)" || die "cannot resolve the Terraform state bucket (MC credentials?)"
    if err="$(hypershift_eks_aws s3api head-object --profile "$HYPERSHIFT_EKS_MC_PROFILE" \
        --bucket "$bucket" --key "$(hypershift_eks_state_key)" 2>&1 >/dev/null)"; then
        return 0
    fi
    [[ "$err" == *"(404)"* ]] && return 1
    die "cannot check Terraform state s3://${bucket}/$(hypershift_eks_state_key): ${err}"
}

hypershift_eks_tf() { AWS_PROFILE="$HYPERSHIFT_EKS_MC_PROFILE" terraform -chdir="$HYPERSHIFT_EKS_TF_DIR" "$@"; }

hypershift_eks_tf_init() {
    hypershift_eks_tf init -input=false -reconfigure \
        -backend-config="bucket=$(hypershift_eks_state_bucket)" \
        -backend-config="key=$(hypershift_eks_state_key)" \
        -backend-config="region=${REGION}" \
        -backend-config="use_lockfile=true" >/dev/null
}

# Static profile values from the rendered deploy/ inputs.
hypershift_eks_rendered() { jq -r --arg k "$1" '.[$k] // empty' "$HYPERSHIFT_EKS_MC_INPUTS"; }

hypershift_eks_dns_parent_domain() {
    awk '/externalDns:/{f=1} f && /domain:/{print $2; exit}' "$HYPERSHIFT_EKS_MC_VALUES"
}

hypershift_eks_mc_ou_path() {
    if [[ -n "${HYPERSHIFT_EKS_MC_OU_PATH:-}" ]]; then
        echo "$HYPERSHIFT_EKS_MC_OU_PATH"
        return
    fi
    local p v
    for p in "/infra/${REGION}/ou-path" "/infra/region-ou-path"; do
        if v=$(hypershift_eks_aws ssm get-parameter --profile "$HYPERSHIFT_EKS_RC_PROFILE" --name "$p" \
            --query Parameter.Value --output text 2>/dev/null) && [[ -n "$v" && "$v" != "None" ]]; then
            echo "$v"
            return
        fi
    done
    die "MC OU path not found in SSM (${HYPERSHIFT_EKS_RC_PROFILE}); set HYPERSHIFT_EKS_MC_OU_PATH"
}

# TF_VAR_* for both apply and destroy.
hypershift_eks_export_tf_vars() {
    [[ -f "$HYPERSHIFT_EKS_MC_INPUTS" ]] || die "rendered inputs not found: ${HYPERSHIFT_EKS_MC_INPUTS} (run: uv run scripts/render.py)"
    local parent
    parent="$(hypershift_eks_dns_parent_domain)"
    [[ -n "$parent" && "$parent" == *.* ]] || die "external-dns domain not found in ${HYPERSHIFT_EKS_MC_VALUES}"

    export TF_VAR_region="$REGION"
    export TF_VAR_run_id="$ID"
    export TF_VAR_expiration
    TF_VAR_expiration="$(date -u -d "+${HYPERSHIFT_EKS_EXPIRATION_HOURS} hours" +%Y-%m-%dT%H:%M:%SZ)"
    export TF_VAR_environment="$HYPERSHIFT_EKS_ENV"
    export TF_VAR_app_code TF_VAR_service_phase TF_VAR_cost_center
    TF_VAR_app_code="$(hypershift_eks_rendered app_code)"
    TF_VAR_service_phase="$(hypershift_eks_rendered service_phase)"
    TF_VAR_cost_center="$(hypershift_eks_rendered cost_center)"
    export TF_VAR_worker_node_ami_id TF_VAR_worker_node_root_volume_size TF_VAR_hcp_slot_count
    TF_VAR_worker_node_ami_id="$(hypershift_eks_rendered worker_node_ami_id)"
    TF_VAR_worker_node_root_volume_size="$(hypershift_eks_rendered worker_node_root_volume_size)"
    TF_VAR_hcp_slot_count="$(hypershift_eks_rendered hcp_slot_count)"
    export TF_VAR_container_image
    TF_VAR_container_image="$(jq -r '.platform_image // empty' "$HYPERSHIFT_EKS_PROVISIONER_INPUTS")"
    export TF_VAR_repository_url="$REPOSITORY_URL"
    export TF_VAR_repository_branch="$REPOSITORY_BRANCH"
    export TF_VAR_hypershift_operator_image="${HO_IMAGE:-}"
    export TF_VAR_public_access_cidrs="${HYPERSHIFT_EKS_PUBLIC_ACCESS_CIDRS:-[\"0.0.0.0/0\"]}"
    export TF_VAR_dns_parent_domain="$parent"
    export TF_VAR_environment_domain="${parent#*.}"
    export TF_VAR_control_aws_profile="$HYPERSHIFT_EKS_CONTROL_PROFILE"
    export TF_VAR_mc_ou_path
    TF_VAR_mc_ou_path="$(hypershift_eks_mc_ou_path)"
}

# IAM (exec-plugin) kubeconfig for the MC; the caller gets an EKS access entry.
hypershift_eks_iam_kubeconfig() {
    local caller role role_arn
    caller="$(hypershift_eks_aws sts get-caller-identity --profile "$HYPERSHIFT_EKS_MC_PROFILE" --query Arn --output text)"
    if [[ "$caller" == *":assumed-role/"* ]]; then
        role="${caller#*:assumed-role/}"; role="${role%%/*}"
        role_arn="$(hypershift_eks_aws iam get-role --profile "$HYPERSHIFT_EKS_MC_PROFILE" --role-name "$role" --query Role.Arn --output text)"
    else
        role_arn="$caller"
    fi
    if ! hypershift_eks_aws eks describe-access-entry --profile "$HYPERSHIFT_EKS_MC_PROFILE" \
        --cluster-name "$MC_ID" --principal-arn "$role_arn" >/dev/null 2>&1; then
        log "creating EKS access entry for ${role_arn}"
        hypershift_eks_aws eks create-access-entry --profile "$HYPERSHIFT_EKS_MC_PROFILE" \
            --cluster-name "$MC_ID" --principal-arn "$role_arn" >/dev/null
    fi
    hypershift_eks_aws eks associate-access-policy --profile "$HYPERSHIFT_EKS_MC_PROFILE" \
        --cluster-name "$MC_ID" --principal-arn "$role_arn" \
        --policy-arn arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy \
        --access-scope type=cluster >/dev/null
    hypershift_eks_aws eks update-kubeconfig --profile "$HYPERSHIFT_EKS_MC_PROFILE" --name "$MC_ID" \
        --kubeconfig "$HYPERSHIFT_EKS_IAM_KUBECONFIG" >/dev/null
}

hypershift_eks_kubectl() { kubectl --kubeconfig "$HYPERSHIFT_EKS_IAM_KUBECONFIG" "$@"; }

# Wait until a command succeeds or the timeout (seconds) expires.
hypershift_eks_wait() {
    local timeout="$1" interval="$2" what="$3"; shift 3
    local deadline=$((SECONDS + timeout))
    until "$@" >/dev/null 2>&1; do
        (( SECONDS < deadline )) || die "timed out after ${timeout}s waiting for ${what}"
        sleep "$interval"
    done
    log "${what}: ready"
}

# --- Progress reporting -------------------------------------------------------

hypershift_eks_fmt_duration() { printf '%dm%02ds' $(( $1 / 60 )) $(( $1 % 60 )); }

HYPERSHIFT_EKS_TIMING_NAMES=()
HYPERSHIFT_EKS_TIMING_SECONDS=()
_HYPERSHIFT_EKS_CMD_START=$SECONDS

# Start/end a named phase; durations are collected for the summary.
hypershift_eks_phase() {
    _HYPERSHIFT_EKS_PHASE="$1"
    _HYPERSHIFT_EKS_PHASE_START=$SECONDS
    log "==> $1"
}
hypershift_eks_phase_done() {
    local d=$(( SECONDS - _HYPERSHIFT_EKS_PHASE_START ))
    HYPERSHIFT_EKS_TIMING_NAMES+=("$_HYPERSHIFT_EKS_PHASE")
    HYPERSHIFT_EKS_TIMING_SECONDS+=("$d")
    log "<== ${_HYPERSHIFT_EKS_PHASE}: done in $(hypershift_eks_fmt_duration "$d")"
}

# Timing table for the phases of this command, e.g.:
#   hc-create timing
#     PHASE                                     DURATION
#     control plane (HostedCluster Available)    11m48s
#     TOTAL                                      38m42s
hypershift_eks_timing_summary() {
    local i width=5 total=$(( SECONDS - _HYPERSHIFT_EKS_CMD_START )) line
    for i in "${!HYPERSHIFT_EKS_TIMING_NAMES[@]}"; do
        (( ${#HYPERSHIFT_EKS_TIMING_NAMES[i]} > width )) && width=${#HYPERSHIFT_EKS_TIMING_NAMES[i]}
    done
    line="$(printf '%*s' $(( width + 12 )) '' | tr ' ' '-')"
    log "$1 timing"
    log "  $(printf "%-${width}s  %8s" PHASE DURATION)"
    log "  ${line}"
    for i in "${!HYPERSHIFT_EKS_TIMING_NAMES[@]}"; do
        log "  $(printf "%-${width}s  %8s" "${HYPERSHIFT_EKS_TIMING_NAMES[i]}" \
            "$(hypershift_eks_fmt_duration "${HYPERSHIFT_EKS_TIMING_SECONDS[i]}")")"
    done
    log "  ${line}"
    log "  $(printf "%-${width}s  %8s" TOTAL "$(hypershift_eks_fmt_duration "$total")")"
}

# MC kubeconfig for status/long waits: the 12h token kubeconfig when it works
# (survives the ~1h container credentials), else the IAM kubeconfig.
hypershift_eks_mc_kubeconfig() {
    if [[ -s "$HYPERSHIFT_EKS_MGMT_KUBECONFIG" ]] && \
        kubectl --kubeconfig "$HYPERSHIFT_EKS_MGMT_KUBECONFIG" get --raw /readyz >/dev/null 2>&1; then
        echo "$HYPERSHIFT_EKS_MGMT_KUBECONFIG"
    else
        echo "$HYPERSHIFT_EKS_IAM_KUBECONFIG"
    fi
}

# Wait until <check> succeeds, printing "<status>" every HYPERSHIFT_EKS_STATUS_INTERVAL
# seconds (default 60). <check> and <status> are function names.
#   hypershift_eks_wait_progress <timeout-seconds> <what> <check> <status>
hypershift_eks_wait_progress() {
    local timeout="$1" what="$2" check="$3" status="$4"
    local start=$SECONDS deadline=$(( SECONDS + timeout )) next=$SECONDS line=""
    local interval="${HYPERSHIFT_EKS_STATUS_INTERVAL:-60}"
    until "$check" >/dev/null 2>&1; do
        if (( SECONDS >= next )); then
            line="$("$status" 2>/dev/null || true)"
            log "[$(hypershift_eks_fmt_duration $(( SECONDS - start )))] ${what}: ${line:-status unavailable}"
            next=$(( SECONDS + interval ))
        fi
        if (( SECONDS >= deadline )); then
            die "timed out after $(hypershift_eks_fmt_duration "$timeout") waiting for ${what}; last status: ${line:-n/a}"
        fi
        sleep 15
    done
    log "${what}: ready after $(hypershift_eks_fmt_duration $(( SECONDS - start )))"
}

hypershift_eks_pull_secret() {
    local ps="${HYPERSHIFT_EKS_PULL_SECRET:-}"
    [[ -n "$ps" && -r "$ps" ]] || die "HYPERSHIFT_EKS_PULL_SECRET must point to a readable pull secret file"
    echo "$ps"
}

# Guest base domain (public zone in the hcp account) for this run.
hypershift_eks_base_domain() { echo "${ID}-apps.$(hypershift_eks_dns_parent_domain)"; }

# Zone ID for a public zone name in the given profile's account (empty if none).
hypershift_eks_zone_id() {
    local profile="$1" name="$2"
    hypershift_eks_aws route53 list-hosted-zones-by-name --profile "$profile" --dns-name "$name" \
        --query "HostedZones[?Name=='${name}.' && Config.PrivateZone==\`false\`].Id | [0]" --output text \
        | sed -e 's|/hostedzone/||' -e 's/^None$//'
}

# Environment (parent) zone ID in the control account.
hypershift_eks_env_zone() {
    local env_domain env_zone
    env_domain="$(hypershift_eks_dns_parent_domain)"; env_domain="${env_domain#*.}"
    env_zone="$(hypershift_eks_zone_id "$HYPERSHIFT_EKS_CONTROL_PROFILE" "$env_domain")"
    [[ -n "$env_zone" ]] || die "environment zone ${env_domain} not found in the control account"
    echo "$env_zone"
}

# Upsert or delete the NS delegation for $2 (zone $3's name servers) in the env zone.
hypershift_eks_delegation() {
    local action="$1" name="$2" ns_json="$3" env_zone
    env_zone="$(hypershift_eks_env_zone)"
    hypershift_eks_aws route53 change-resource-record-sets --profile "$HYPERSHIFT_EKS_CONTROL_PROFILE" \
        --hosted-zone-id "$env_zone" --change-batch "$(jq -n --arg a "$action" --arg n "$name" --argjson ns "$ns_json" \
        '{Changes:[{Action:$a,ResourceRecordSet:{Name:$n,Type:"NS",TTL:300,ResourceRecords:[$ns[]|{Value:.}]}}]}')" >/dev/null
}

# Delete the NS delegation for a name from the environment zone. Returns 1 when
# no delegation exists; any other failure is fatal, so callers stop before
# deleting the child zone whose nameservers a retry would need.
hypershift_eks_delegation_delete() {
    local name="$1" env_zone rrset
    env_zone="$(hypershift_eks_env_zone)"
    rrset="$(hypershift_eks_aws route53 list-resource-record-sets --profile "$HYPERSHIFT_EKS_CONTROL_PROFILE" \
        --hosted-zone-id "$env_zone" --start-record-name "$name" --start-record-type NS --max-items 1 \
        --output json | jq -c --arg n "${name}." '[.ResourceRecordSets[] | select(.Name == $n and .Type == "NS")][0] // empty')" \
        || die "cannot read the NS delegation for ${name}"
    [[ -n "$rrset" ]] || return 1
    hypershift_eks_aws route53 change-resource-record-sets --profile "$HYPERSHIFT_EKS_CONTROL_PROFILE" \
        --hosted-zone-id "$env_zone" --change-batch "$(jq -n --argjson r "$rrset" '{Changes:[{Action:"DELETE",ResourceRecordSet:$r}]}')" \
        >/dev/null || die "cannot delete the NS delegation for ${name}"
}

# HyperShift operator image: running on the MC, else HO_IMAGE, else the chart value.
hypershift_eks_ho_image() {
    local img=""
    img="$(hypershift_eks_kubectl -n hypershift get deploy operator \
        -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || true)"
    [[ -n "$img" ]] || img="${HO_IMAGE:-}"
    [[ -n "$img" ]] || img="$(awk '/^  hypershift:/{f=1} f && /image:/{print $2; exit}' \
        "${HYPERSHIFT_EKS_ROOT}/argocd/config/management-cluster/hypershift/values.yaml")"
    [[ -n "$img" ]] || die "cannot determine the HyperShift operator image"
    echo "$img"
}

# hypershift CLI extracted from the operator image (versions match). Prints its path.
hypershift_eks_hypershift_cli() {
    local cli="${HYPERSHIFT_EKS_BIN_DIR}/hypershift" img
    if [[ ! -x "$cli" ]]; then
        img="$(hypershift_eks_ho_image)"
        log "extracting hypershift CLI from ${img}"
        oc image extract "$img" --path "/usr/bin/hypershift:${HYPERSHIFT_EKS_BIN_DIR}" \
            --registry-config "$(hypershift_eks_pull_secret)" --confirm >/dev/null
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
hypershift_eks_hs() {
    local cli profiles_file="${AWS_CONFIG_FILE:-${AWS_SHARED_CREDENTIALS_FILE:-}}"
    cli="$(hypershift_eks_hypershift_cli)"
    if [[ -n "$profiles_file" ]]; then
        AWS_SHARED_CREDENTIALS_FILE="$profiles_file" AWS_PROFILE="$HYPERSHIFT_EKS_HCP_PROFILE" \
            AWS_REGION="$REGION" AWS_DEFAULT_REGION="$REGION" \
            KUBECONFIG="$HYPERSHIFT_EKS_IAM_KUBECONFIG" "$cli" "$@"
    else
        AWS_PROFILE="$HYPERSHIFT_EKS_HCP_PROFILE" AWS_REGION="$REGION" AWS_DEFAULT_REGION="$REGION" \
            KUBECONFIG="$HYPERSHIFT_EKS_IAM_KUBECONFIG" "$cli" "$@"
    fi
}
