#!/usr/bin/env bash
# Provision or destroy Regional Cluster infrastructure.
# Called from: scripts/buildspec/provision-cluster.sh
set -euo pipefail

source scripts/pipeline-common/lib.sh
source scripts/pipeline-common/terraform-lib.sh

preflight_check
config_load regional

# PINNED_REVISION is exported by the (main-sourced) buildspec. A commit SHA
# (pinned environment) takes precedence so the ECS bootstrap clones that
# revision and stamps it as the ArgoCD root Application targetRevision and
# the git_revision annotation. "main" is the unpinned sentinel: fall back to
# REPOSITORY_BRANCH — which is "main" for standing environments but the
# ephemeral branch for eph pipelines — instead of shadowing it.
if [[ -n "${PINNED_REVISION:-}" && "${PINNED_REVISION:-}" != "main" ]]; then
    _REPO_BRANCH="${PINNED_REVISION}"
else
    _REPO_BRANCH="${REPOSITORY_BRANCH:-main}"
fi

require_nonempty_vars "RC core runtime" \
    TARGET_ACCOUNT_ID TARGET_REGION REGIONAL_ID REPOSITORY_URL PLATFORM_IMAGE
validate_aws_account_id "TARGET_ACCOUNT_ID" "${TARGET_ACCOUNT_ID}"
tf_require_nonempty_json_vars "${DEPLOY_CONFIG_FILE}" "RC core" \
    regional_id environment deployment_name app_code service_phase cost_center
tf_require_json_vars "${DEPLOY_CONFIG_FILE}" "RC" \
    zoa_lambda_image_tag zoa_runner_image_tag \
    zoa_lambda_source_image zoa_runner_source_image worker_node_ami_id eph_prefix \
    enable_rate_limit_redis seaplane_db_instance_class \
    seaplane_db_skip_final_snapshot seaplane_db_performance_insights_enabled \
    seaplane_db_monitoring_interval worker_node_root_volume_size \
    zoa_boundary_session_idle_timeout_seconds zoa_boundary_session_stale_creating_seconds \
    zoa_boundary_session_max_duration_hours \
    zoa_lambda_api_concurrency zoa_lambda_worker_concurrency zoa_lambda_access_concurrency \
    zoa_access_trusted_assumer_role_names zoa_access_trusted_assumer_role_name_suffixes
tf_require_nonempty_json_vars "${DEPLOY_CONFIG_FILE}" "RC ZOA boundary" \
    zoa_boundary_image_tag zoa_boundary_source_image

_CONFIG_REGIONAL_ID=$(jq -r '.regional_id // empty' "${DEPLOY_CONFIG_FILE}")
_CONFIG_ENVIRONMENT=$(jq -r '.environment // empty' "${DEPLOY_CONFIG_FILE}")
if [[ "${_CONFIG_REGIONAL_ID}" != "${REGIONAL_ID}" ]]; then
    echo "ERROR: RC regional_id mismatch: config=${_CONFIG_REGIONAL_ID}, runtime=${REGIONAL_ID}" >&2
    exit 1
fi
if [[ "${_CONFIG_ENVIRONMENT}" != "${ENVIRONMENT}" ]]; then
    echo "ERROR: RC environment mismatch: config=${_CONFIG_ENVIRONMENT}, runtime=${ENVIRONMENT}" >&2
    exit 1
fi

_ZOA_LAMBDA_IMAGE_TAG=$(jq -r '.zoa_lambda_image_tag // empty' "$DEPLOY_CONFIG_FILE")
_ZOA_RUNNER_IMAGE_TAG=$(jq -r '.zoa_runner_image_tag // empty' "$DEPLOY_CONFIG_FILE")
if [[ "${IS_DESTROY:-false}" != "true" ]]; then
    tf_require_nonempty_json_vars "${DEPLOY_CONFIG_FILE}" "RC ZOA" \
        zoa_lambda_image_tag zoa_runner_image_tag \
        zoa_lambda_source_image zoa_runner_source_image
fi

# Terraform configuration values come from the rendered deployment JSON.
tf_export_json_vars "${DEPLOY_CONFIG_FILE}" \
    account_access_environment_id \
    account_access_table_arn account_access_table_region \
    platform_api_namespace platform_api_service_account \
    regional_id environment deployment_name app_code service_phase cost_center \
    enable_bastion enable_cloudtrail enable_sso_api sso_environment enable_pagerduty pagerduty_escalation_policy_id \
    enable_rate_limit_redis seaplane_db_instance_class seaplane_db_deletion_protection \
    zoa_dynamodb_deletion_protection \
    seaplane_db_skip_final_snapshot seaplane_db_performance_insights_enabled \
    seaplane_db_monitoring_interval enable_api_custom_domain zone_shard_count \
    enable_sns_alerting enable_sre_tools_gateway enable_sre_public_access \
    sre_allowed_source_cidrs enable_sre_oidc_auth sre_oidc_issuer_url \
    sre_grafana_oidc_client_id sre_argocd_oidc_client_id \
    sre_prometheus_oidc_client_id sre_thanos_oidc_client_id environment_domain \
    eph_prefix zoa_lambda_image_tag zoa_runner_image_tag \
    zoa_lambda_source_image zoa_runner_source_image \
    zoa_boundary_session_idle_timeout_seconds zoa_boundary_session_stale_creating_seconds \
    zoa_boundary_session_max_duration_hours zoa_lambda_api_concurrency \
    zoa_lambda_worker_concurrency zoa_lambda_access_concurrency \
    zoa_access_trusted_assumer_role_names zoa_access_trusted_assumer_role_name_suffixes \
    worker_node_ami_id worker_node_root_volume_size eks_addon_versions authz_tables authz_dynamodb_deletion_protection \
    enable_regional_platform oidc_bucket_force_destroy
_REGIONAL_PLATFORM=$(parseBool '.enable_regional_platform' true "$DEPLOY_CONFIG_FILE")
_zoa_boundary_image_tag=$(jq -r '.zoa_boundary_image_tag // ""' "$DEPLOY_CONFIG_FILE")
_zoa_boundary_source_image=$(jq -r '.zoa_boundary_source_image // ""' "$DEPLOY_CONFIG_FILE")
export TF_VAR_zoa_boundary_image="${_zoa_boundary_source_image}:${_zoa_boundary_image_tag}"

# Save central credentials as a named AWS profile so Terraform's aws.central
# provider can access the central account after use_mc_account switches
# ambient creds to the target account.
aws configure set aws_access_key_id     "$_CENTRAL_AWS_ACCESS_KEY_ID"     --profile central
aws configure set aws_secret_access_key "$_CENTRAL_AWS_SECRET_ACCESS_KEY" --profile central
aws configure set aws_session_token     "$_CENTRAL_AWS_SESSION_TOKEN"     --profile central
aws configure set region                "${TARGET_REGION}"                --profile central
export TF_VAR_central_aws_profile="central"

# Fetch PagerDuty token if enabled.
_RAW_PD=$(jq -r '.enable_pagerduty // false' "$DEPLOY_CONFIG_FILE")
if [ "$_RAW_PD" == "true" ] || [ "$_RAW_PD" == "1" ]; then
    PAGERDUTY_TOKEN=$(secrets_manager_get "pagerduty/service-account" "us-east-1" required)
    export PAGERDUTY_TOKEN
fi

# Resolve MC account IDs from central /infra/* while ambient creds are still the CodeBuild (central) role.
export TF_VAR_management_clusters
TF_VAR_management_clusters=$(build_management_clusters_tf_var "$DEPLOY_CONFIG_FILE")

if [[ "${IS_DESTROY:-false}" != "true" && "${_REGIONAL_PLATFORM}" == "true" ]]; then
    export TF_VAR_zoa_approval_root_approver_uids
    TF_VAR_zoa_approval_root_approver_uids=$(get_zoa_approval_root_approver_uids_from_central) || {
        echo "ERROR: missing SSM /infra/zoa/approval-directory/root_approver_uids" >&2
        exit 1
    }
fi

use_mc_account

# Configure Terraform backend (state in target account)
export TF_STATE_BUCKET="terraform-state-${TARGET_ACCOUNT_ID}-${TARGET_REGION}"
export TF_STATE_KEY="regional-cluster/${REGIONAL_ID}.tfstate"
export TF_STATE_REGION="${TARGET_REGION}"

# Set runtime Terraform variables.
export TF_VAR_region="${TARGET_REGION}"

export TF_VAR_repository_url="${REPOSITORY_URL}"
export TF_VAR_repository_branch="${_REPO_BRANCH}"

export TF_VAR_container_image="${PLATFORM_IMAGE}"

TF_VAR_enable_sre_public_access=$(parseBool '.enable_sre_public_access' false "$DEPLOY_CONFIG_FILE")
# SRE UI ALB allowed source CIDRs from SSM (public mode only; not committed to the repo)
if [ "$TF_VAR_enable_sre_public_access" = "true" ]; then
    TF_VAR_sre_allowed_source_cidrs=$(aws ssm get-parameter \
        --name "/infra/sre-ui-alb/allowed-source-cidrs" \
        --query 'Parameter.Value' \
        --output text \
        --region "${TARGET_REGION}" 2>/dev/null || true)
    if [ -z "${TF_VAR_sre_allowed_source_cidrs}" ]; then
        echo "ERROR: SSM parameter /infra/sre-ui-alb/allowed-source-cidrs not found in account ${TARGET_ACCOUNT_ID} region ${TARGET_REGION}" >&2
        exit 1
    fi
else
    TF_VAR_sre_allowed_source_cidrs=$(jq -c '.sre_allowed_source_cidrs // []' "$DEPLOY_CONFIG_FILE")
fi
export TF_VAR_sre_allowed_source_cidrs

# SRE OIDC secrets remain dynamically loaded.
TF_VAR_enable_sre_oidc_auth=$(parseBool '.enable_sre_oidc_auth' false "$DEPLOY_CONFIG_FILE")
if [ "$TF_VAR_enable_sre_oidc_auth" = "true" ]; then
    for svc in grafana argocd prometheus thanos; do
        secret=$(secrets_manager_get "sre-ui-alb/${svc}/oidc-client-secret" "${TARGET_REGION}" required)
        export "TF_VAR_sre_${svc}_oidc_client_secret=${secret}"
    done
fi

# MC OU path from SSM - backward-compatible: try new env-less path first, then the
# legacy env-scoped path, then the oldest flat path. The env segment is being
# dropped because each account holds exactly one environment (see account-config).
TF_VAR_mc_ou_path=$(ssm_get_param_with_fallback \
    "${TARGET_REGION}" \
    "/infra/${TARGET_REGION}/ou-path" \
    "/infra/${ENVIRONMENT}/${TARGET_REGION}/ou-path" \
    "/infra/region-ou-path") || TF_VAR_mc_ou_path=""

if [ -z "${TF_VAR_mc_ou_path}" ]; then
    echo "ERROR: MC OU path not found in SSM" >&2
    echo "For stage: parameter is created by rosa-seaplane-internal/infra/modules/account-config" >&2
    echo "For ephemeral/integration: manually create at /infra/${TARGET_REGION}/ou-path (new), /infra/${ENVIRONMENT}/${TARGET_REGION}/ou-path (legacy) or /infra/region-ou-path (oldest)" >&2
    exit 1
fi
export TF_VAR_mc_ou_path
export TF_VAR_region_ou_path="${TF_VAR_mc_ou_path}"  # Pass through to terraform

if [ -n "${ENVIRONMENT_DOMAIN:-}" ]; then
    export TF_VAR_environment_domain="${ENVIRONMENT_DOMAIN}"
fi
if [ -n "${ENVIRONMENT_HOSTED_ZONE_ID:-}" ]; then
    export TF_VAR_environment_hosted_zone_id="${ENVIRONMENT_HOSTED_ZONE_ID}"
fi

# DNS shard account ID. dns.shard0_account_id (per env) is an
# ssm:///infra/<region>/dns00/account_id reference resolved here to a 12-digit
# ID, so the aws.dns_shard0 provider creates the zone shards and dns-zone-operator
# role in the DNS shard account. The param lives in the RC account (written by
# account-config), so resolve it with RC-account creds like ou-path above. A
# set-but-unresolvable reference is fatal: the shard account is minted by
# rosa-seaplane-internal and must exist first.
_DNS_SHARD0_ACCOUNT_ID=$(jq -r '.dns_shard0_account_id // ""' "${DEPLOY_CONFIG_FILE}")
if [[ "${_DNS_SHARD0_ACCOUNT_ID}" =~ ^ssm:// ]]; then
    _DNS_SHARD0_SSM_PARAM="${_DNS_SHARD0_ACCOUNT_ID#ssm://}"
    if ! _DNS_SHARD0_ACCOUNT_ID=$(ssm_get_param_with_fallback "${TARGET_REGION}" "${_DNS_SHARD0_SSM_PARAM}") || [ -z "${_DNS_SHARD0_ACCOUNT_ID}" ]; then
        echo "ERROR: DNS shard account SSM parameter ${_DNS_SHARD0_SSM_PARAM} not found in the RC account (region ${TARGET_REGION})" >&2
        echo "The DNS shard account is minted by rosa-seaplane-internal (dns_zone_shards in env.hcl); apply its account-config (writes this param) before the RC." >&2
        exit 1
    fi
fi
if [ -n "${_DNS_SHARD0_ACCOUNT_ID}" ] && [[ ! "${_DNS_SHARD0_ACCOUNT_ID}" =~ ^[0-9]{12}$ ]]; then
    echo "ERROR: resolved dns_shard0_account_id '${_DNS_SHARD0_ACCOUNT_ID}' is not a 12-digit AWS account ID" >&2
    exit 1
fi
export TF_VAR_dns_shard0_account_id="${_DNS_SHARD0_ACCOUNT_ID}"

export ENVIRONMENT="${ENVIRONMENT:-staging}"

# Determine terraform action
DELETE_FLAG="${IS_DESTROY:-false}"

TERRAFORM_ACTION="apply"
[ "${DELETE_FLAG}" == "true" ] && TERRAFORM_ACTION="destroy"

echo "RC ${REGIONAL_ID}: terraform ${TERRAFORM_ACTION} in ${TARGET_ACCOUNT_ID}/${TARGET_REGION}"

print_provision_param_summary "RC" \
    "regional_id" "config" "${_CONFIG_REGIONAL_ID}" \
    "REGIONAL_ID" "runtime" "${REGIONAL_ID}" \
    "TARGET_ACCOUNT_ID" "runtime" "${TARGET_ACCOUNT_ID}" \
    "TARGET_REGION" "runtime" "${TARGET_REGION}" \
    "REPOSITORY_URL" "runtime" "${REPOSITORY_URL}" \
    "REPOSITORY_BRANCH" "runtime" "${_REPO_BRANCH}" \
    "PLATFORM_IMAGE" "runtime" "${PLATFORM_IMAGE}" \
    "TF_VAR_management_clusters" "derived" "${TF_VAR_management_clusters}" \
    "TF_VAR_region_ou_path" "SSM" "${TF_VAR_region_ou_path}" \
    "TF_VAR_zoa_approval_root_approver_uids" "central SSM" "(set)" \
    "zoa_lambda_image_tag" "config" "${_ZOA_LAMBDA_IMAGE_TAG}" \
    "zoa_runner_image_tag" "config" "${_ZOA_RUNNER_IMAGE_TAG}" \
    "TF_STATE_BUCKET" "runtime" "${TF_STATE_BUCKET}" \
    "TF_STATE_KEY" "runtime" "${TF_STATE_KEY}"

# The association table belongs to the environment, with its own Terraform state.
# Provision it before the RC, and retain it when this regional deployment is removed.
if [[ ! "${TF_VAR_account_access_environment_id:-}" =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,127}$ ||
      ! "${TF_VAR_account_access_table_region:-}" =~ ^[a-z]{2}(-[a-z]+)+-[0-9]+$ ]]; then
    echo "ERROR: installer-role PoC requires a valid environment ID and table hosting region" >&2
    exit 1
fi

# An explicit ARN consumes an existing table. With no ARN, provision the
# environment's table and derive its ARN only for this pipeline invocation.
if [[ -z "${TF_VAR_account_access_table_arn:-}" ]]; then
    export TF_VAR_account_access_table_arn="arn:aws:dynamodb:${TF_VAR_account_access_table_region}:${TARGET_ACCOUNT_ID}:table/${TF_VAR_account_access_environment_id}-account-access"

    # Final table cleanup is separate from regional teardown. Without the regional
    # platform there is no Platform API to use the table, so none is provisioned.
    if [[ "${IS_DESTROY:-false}" != "true" && "${_REGIONAL_PLATFORM}" != "false" ]]; then
        (
            export TF_VAR_region="$TF_VAR_account_access_table_region"
            tf_export_json_vars "$DEPLOY_CONFIG_FILE" \
                account_access_enable_pitr account_access_deletion_protection \
                account_access_consumer_role_arns
            tf_init_backend terraform/config/account-access-dynamodb-provisioning \
                "$TF_STATE_BUCKET" \
                "account-access-dynamodb/${TF_VAR_account_access_environment_id}.tfstate" \
                "$TF_STATE_REGION"
            tf_apply terraform/config/account-access-dynamodb-provisioning apply
        )
    fi
fi

# Initialize the regional backend
tf_init_backend \
    terraform/config/regional-cluster \
    "${TF_STATE_BUCKET}" \
    "${TF_STATE_KEY}" \
    "${TF_STATE_REGION}"

# Apply or destroy
tf_apply terraform/config/regional-cluster "${TERRAFORM_ACTION}"

if [[ "${TERRAFORM_ACTION}" == "apply" && "${_REGIONAL_PLATFORM}" == "false" ]]; then
    # No regional platform: only the DNS + OIDC hand-off the MC consumes.
    tf_validate_outputs terraform/config/regional-cluster "RC" \
        "regional_hosted_zone_id" \
        "dns_zone_operator_role_arn|^arn:" \
        "oidc_cloudfront_domain" "oidc_bucket_name" "oidc_bucket_arn|^arn:" "oidc_bucket_region" || exit 1
elif [[ "${TERRAFORM_ACTION}" == "apply" ]]; then
    _RC_REQUIRED_OUTPUTS=(
        "cluster_name"
        "cluster_endpoint|^https://"
        "vpc_id|^vpc-"
        "api_gateway_invoke_url|^https://"
        "rhobs_api_url|^https://"
    )
    if [[ -n "${TF_VAR_management_clusters}" ]]; then
        _RC_REQUIRED_OUTPUTS+=(
            "oidc_cloudfront_domain"
            "oidc_bucket_name"
            "oidc_bucket_arn|^arn:"
            "oidc_bucket_region"
        )
    fi
    _RC_REQUIRED_OUTPUTS+=(
        "zoa_bucket_arn|^arn:"
        "zoa_kms_key_arn|^arn:"
        "zoa_table_name"
        "zoa_audit_table_name"
        "zoa_sessions_table_name"
        "zoa_breakglass_table_name"
        "zoa_uploader_role_arn|^arn:"
        "zoa_data_access_role_arn|^arn:"
        "zoa_access_lambda_role_arn|^arn:"
        "zoa_lambda_ecr_url"
        "zoa_api_function_url|^https://"
    )
    tf_validate_outputs terraform/config/regional-cluster "RC" "${_RC_REQUIRED_OUTPUTS[@]}" || exit 1
fi
