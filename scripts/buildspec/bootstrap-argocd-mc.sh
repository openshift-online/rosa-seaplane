#!/usr/bin/env bash
# Bootstrap ArgoCD on a Management Cluster.
# Called from: scripts/buildspec/provision-cluster.sh
set -euo pipefail

source scripts/pipeline-common/lib.sh

preflight_check
config_load management

require_nonempty_vars "MC bootstrap core" \
    TARGET_ACCOUNT_ID TARGET_REGION MANAGEMENT_ID REGIONAL_AWS_ACCOUNT_ID
validate_aws_account_id "TARGET_ACCOUNT_ID" "${TARGET_ACCOUNT_ID}"
validate_aws_account_id "REGIONAL_AWS_ACCOUNT_ID" "${REGIONAL_AWS_ACCOUNT_ID}"

RESOLVED_REGIONAL_ACCOUNT_ID="${REGIONAL_AWS_ACCOUNT_ID}"

DELETE_FLAG="${IS_DESTROY:-false}"

if [ "${DELETE_FLAG}" == "true" ]; then
    echo "delete=true — skipping ArgoCD bootstrap"
    exit 0
fi

# Read RHOBS API URL from RC terraform state.
# The RC pipeline runs in parallel — wait for the output to appear.
_resolve_rc_account
RESOLVED_REGIONAL_ACCOUNT_ID="${_RESOLVED_RC_ACCOUNT_ID}"
_RC_STATE_BUCKET="terraform-state-${RESOLVED_REGIONAL_ACCOUNT_ID}-${TARGET_REGION}"
_RC_CONFIG_FILE=$(config_path_for_mode regional)
_RC_REGIONAL_ID=$(jq -r '.regional_id // "regional"' "$_RC_CONFIG_FILE" 2>/dev/null || echo "regional")
_RC_STATE_KEY="regional-cluster/${_RC_REGIONAL_ID}.tfstate"
_RC_TF_DIR="terraform/config/regional-cluster"

# Assume child admin role in RC account to access state bucket (scoped access instead of org-wide).
echo "Assuming ${CHILD_ADMIN_ROLE_NAME} in RC account ${RESOLVED_REGIONAL_ACCOUNT_ID} for state access..."
_rc_creds=$(aws sts assume-role \
    --role-arn "arn:aws:iam::${RESOLVED_REGIONAL_ACCOUNT_ID}:role/${CHILD_ADMIN_ROLE_NAME}" \
    --role-session-name "mc-read-rc-state-${MANAGEMENT_ID}" \
    --query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' \
    --output text)
AWS_ACCESS_KEY_ID=$(echo "$_rc_creds" | awk '{print $1}') \
AWS_SECRET_ACCESS_KEY=$(echo "$_rc_creds" | awk '{print $2}') \
AWS_SESSION_TOKEN=$(echo "$_rc_creds" | awk '{print $3}') \
terraform -chdir="$_RC_TF_DIR" init -reconfigure \
    -backend-config="bucket=${_RC_STATE_BUCKET}" \
    -backend-config="key=${_RC_STATE_KEY}" \
    -backend-config="region=${TARGET_REGION}" \
    -backend-config="use_lockfile=true" >/dev/null 2>&1

_RC_TIMEOUT=1800
_RC_START=$(date +%s)
export RHOBS_API_URL=""
# Conformance mode: no RC observability gateway, so don't wait for rhobs_api_url.
_HYPERSHIFT_CONFORMANCE=$(parseBool '.hypershift_conformance' false "$DEPLOY_CONFIG_FILE")
while [ "${_HYPERSHIFT_CONFORMANCE}" != "true" ] && [ -z "$RHOBS_API_URL" ]; do
    RHOBS_API_URL=$(
        AWS_ACCESS_KEY_ID=$(echo "$_rc_creds" | awk '{print $1}') \
        AWS_SECRET_ACCESS_KEY=$(echo "$_rc_creds" | awk '{print $2}') \
        AWS_SESSION_TOKEN=$(echo "$_rc_creds" | awk '{print $3}') \
        terraform -chdir="$_RC_TF_DIR" output -raw rhobs_api_url 2>/dev/null || echo ""
    )
    if [ -n "$RHOBS_API_URL" ]; then
        break
    fi
    _ELAPSED=$(( $(date +%s) - _RC_START ))
    if [ "$_ELAPSED" -ge "$_RC_TIMEOUT" ]; then
        echo "ERROR: rhobs_api_url not available after $((_ELAPSED / 60))m" >&2
        exit 1
    fi
    echo "Waiting for RC rhobs_api_url (${_ELAPSED}s elapsed)..."
    sleep 30
done

if [[ "${_HYPERSHIFT_CONFORMANCE}" != "true" && ! "$RHOBS_API_URL" =~ ^https:// ]]; then
    echo "ERROR: RC rhobs_api_url is present but invalid: ${RHOBS_API_URL}" >&2
    exit 1
fi

# DNS_ZONE_OPERATOR_ROLE_ARN comes from the RC terraform output (the RC creates
# the role, in the DNS shard account when configured), read with RC creds like
# rhobs_api_url above. OIDC key reader is in the RC account, so derive it.
DNS_ZONE_OPERATOR_ROLE_ARN=$(
    AWS_ACCESS_KEY_ID=$(echo "$_rc_creds" | awk '{print $1}') \
    AWS_SECRET_ACCESS_KEY=$(echo "$_rc_creds" | awk '{print $2}') \
    AWS_SESSION_TOKEN=$(echo "$_rc_creds" | awk '{print $3}') \
    terraform -chdir="$_RC_TF_DIR" output -raw dns_zone_operator_role_arn 2>/dev/null || echo ""
)
export DNS_ZONE_OPERATOR_ROLE_ARN
if [[ ! "$DNS_ZONE_OPERATOR_ROLE_ARN" =~ ^arn: ]]; then
    echo "ERROR: RC dns_zone_operator_role_arn output missing or invalid: ${DNS_ZONE_OPERATOR_ROLE_ARN}" >&2
    exit 1
fi
export OIDC_KEY_READER_ROLE_ARN="arn:aws:iam::${RESOLVED_REGIONAL_ACCOUNT_ID}:role/${_RC_REGIONAL_ID}-oidc-key-reader"

print_provision_param_summary "MC ArgoCD bootstrap" \
    "MANAGEMENT_ID" "runtime" "${MANAGEMENT_ID}" \
    "TARGET_ACCOUNT_ID" "runtime" "${TARGET_ACCOUNT_ID}" \
    "REGIONAL_AWS_ACCOUNT_ID" "RC state" "${RESOLVED_REGIONAL_ACCOUNT_ID}" \
    "RC_STATE_BUCKET" "RC state" "${_RC_STATE_BUCKET}" \
    "RC_STATE_KEY" "RC state" "${_RC_STATE_KEY}" \
    "RHOBS_API_URL" "RC state" "${RHOBS_API_URL}" \
    "DNS_ZONE_OPERATOR_ROLE_ARN" "RC derived" "${DNS_ZONE_OPERATOR_ROLE_ARN}" \
    "OIDC_KEY_READER_ROLE_ARN" "RC derived" "${OIDC_KEY_READER_ROLE_ARN}"

# Read the registry account parameter with the MC account's credentials.
use_mc_account
resolve_image_registry_account_id_from_target \
    "$(jq -r '.image_registry_account_id // empty' "$DEPLOY_CONFIG_FILE")"
# Read ECR mirror config from the MC account's own SSM parameters.
# The MC account holds /infra/image-registry/* written by its account-config unit.
resolve_ecr_mirror_config_from_target
terraform_init_backend management-cluster "${TARGET_REGION}" "${MANAGEMENT_ID}"
bootstrap_argocd management-cluster "${TARGET_ACCOUNT_ID}"
