#!/bin/bash
# Dump kubectl get pods -A JSON from RC and MC via the log-collector ECS task
# (same VPC path as dump-env.sh). Used after e2e to classify images that
# actually ran on platform nodes (ROSAENG-67996).
#
# CLUSTER_PREFIX must be set (empty string for standing env names).
# AWS_CONFIG_FILE must provide rrp-rc and rrp-mc.
#
# Optional:
#   LOG_OUTPUT_DIR — where to extract pods.json (default: /tmp/...-images-...)

set -uo pipefail

export AWS_REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-$(aws configure get region 2>/dev/null || echo "us-east-1")}}"

use_profile() {
    local account_type="$1"
    case "$account_type" in
        regional)   export AWS_PROFILE="rrp-rc" ;;
        management) export AWS_PROFILE="rrp-mc" ;;
        *) echo "  Unknown account type: $account_type"; return 1 ;;
    esac
    if ! aws sts get-caller-identity --query Account --output text > /dev/null 2>&1; then
        echo "  ERROR: AWS profile '${AWS_PROFILE}' failed authentication"
        return 1
    fi
}

ensure_logs_bucket() {
    local account_id="$1"
    local region="$2"
    local bucket="bastion-log-collection-${account_id}-${region}-an"

    if aws s3api head-bucket --bucket "$bucket" 2>/dev/null; then
        return 0
    fi

    echo "  Creating log-collection bucket ${bucket}..."
    aws s3api create-bucket \
        --bucket "$bucket" \
        --bucket-namespace account-regional \
        --region "$region" > /dev/null

    aws s3api put-public-access-block \
        --bucket "$bucket" \
        --public-access-block-configuration \
            BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true > /dev/null

    aws s3api put-bucket-lifecycle-configuration \
        --bucket "$bucket" \
        --lifecycle-configuration '{"Rules":[{"ID":"expire-logs","Status":"Enabled","Filter":{"Prefix":""},"Expiration":{"Days":7},"AbortIncompleteMultipartUpload":{"DaysAfterInitiation":1}}]}' > /dev/null
}

discover_mc_clusters() {
    local prefix="$1"
    local cluster_output
    cluster_output=$(aws ecs list-clusters --query 'clusterArns[*]' --output text 2>&1) || {
        echo "  ERROR: aws ecs list-clusters failed: $cluster_output" >&2
        return 1
    }
    echo "$cluster_output" \
        | tr '\t' '\n' \
        | grep -oE "[^/]+$" \
        | grep "^${prefix}mc.*-bastion$" \
        | sed 's/-bastion$//' \
        | sort -u
}

dump_pods() {
    local cluster_id="$1"
    local out_dir="$2"

    echo "==> Dumping pod images from ${cluster_id}..."

    local ecs_cluster="${cluster_id}-bastion"
    local task_def="${cluster_id}-log-collector"
    local account_id region
    account_id=$(aws sts get-caller-identity --query Account --output text) \
        || { echo "  Could not determine account ID"; return 1; }
    region="${AWS_REGION}"
    local s3_bucket="bastion-log-collection-${account_id}-${region}-an"

    ensure_logs_bucket "$account_id" "$region"
    local s3_key
    s3_key="cluster-images-$(date +%s%N)-$$-${RANDOM}.tar.gz"

    local sg_id subnets vpc_id
    sg_id=$(aws ec2 describe-security-groups \
        --filters "Name=group-name,Values=${cluster_id}-bastion" \
        --query 'SecurityGroups[0].GroupId' --output text 2>/dev/null) \
        || { echo "  Could not find security group for ${cluster_id}"; return 1; }
    [[ "$sg_id" != "None" && -n "$sg_id" ]] \
        || { echo "  Security group '${cluster_id}-bastion' not found"; return 1; }

    vpc_id=$(aws ec2 describe-security-groups \
        --group-ids "$sg_id" \
        --query 'SecurityGroups[0].VpcId' --output text)

    subnets=$(aws ec2 describe-subnets \
        --filters "Name=vpc-id,Values=${vpc_id}" "Name=tag:Name,Values=*private*" \
        --query 'Subnets[].SubnetId' --output text \
        | tr '\t' ',') \
        || { echo "  Could not find private subnets for ${cluster_id}"; return 1; }

    local ecs_command script_b64
    ecs_command=$(cat <<'EOFCMD'
set -euo pipefail
aws eks update-kubeconfig --name "$CLUSTER_NAME" --region "$AWS_REGION"
mkdir -p /tmp/inspect-logs
kubectl get pods --all-namespaces -o json > /tmp/inspect-logs/pods.json
tar czf /tmp/inspect-logs.tar.gz -C /tmp inspect-logs
aws s3 cp /tmp/inspect-logs.tar.gz "s3://$S3_BUCKET/$S3_KEY"
EOFCMD
)
    script_b64=$(printf '%s' "$ecs_command" | gzip -9 | base64)

    local overrides_json
    overrides_json=$(jq -n \
        --arg bucket "$s3_bucket" \
        --arg key "$s3_key" \
        --arg script_b64 "$script_b64" \
        '{containerOverrides: [{
            name: "log-collector",
            environment: [
                {name: "S3_BUCKET", value: $bucket},
                {name: "S3_KEY", value: $key},
                {name: "DUMP_SCRIPT_B64", value: $script_b64}
            ],
            command: ["echo \"$DUMP_SCRIPT_B64\" | base64 -d | gunzip | bash"]
        }]}')

    echo "  Launching dump task..."
    local run_task_output
    run_task_output=$(AWS_PAGER="" aws ecs run-task \
        --cluster "$ecs_cluster" \
        --task-definition "$task_def" \
        --launch-type FARGATE \
        --network-configuration "awsvpcConfiguration={subnets=[$subnets],securityGroups=[$sg_id],assignPublicIp=DISABLED}" \
        --overrides "$overrides_json") \
        || { echo "  Failed to launch dump task for ${cluster_id}"; return 1; }

    local failures
    failures=$(echo "$run_task_output" | jq -r '.failures[0].reason // empty')
    if [[ -n "$failures" ]]; then
        echo "  ECS run-task failed for ${cluster_id}: $failures"
        return 1
    fi

    local task_arn task_id
    task_arn=$(echo "$run_task_output" | jq -r '.tasks[0].taskArn // empty')
    if [[ -z "$task_arn" ]]; then
        echo "  ECS run-task returned no taskArn for ${cluster_id}"
        return 1
    fi

    task_id=$(echo "$task_arn" | awk -F'/' '{print $NF}')
    echo "  Task started: $task_id"

    echo "  Waiting for dump task to finish..."
    if ! aws ecs wait tasks-stopped --cluster "$ecs_cluster" --tasks "$task_id"; then
        echo "  Waiter timed out for ${cluster_id}"
        return 1
    fi

    local describe_output exit_code
    describe_output=$(aws ecs describe-tasks \
        --cluster "$ecs_cluster" --tasks "$task_id")
    exit_code=$(echo "$describe_output" | jq -r '.tasks[0].containers[0].exitCode // empty')

    if [[ "$exit_code" != "0" ]]; then
        echo "  Dump task exited with code ${exit_code:-unknown} for ${cluster_id}"
        echo "  Check CloudWatch logs: /ecs/${cluster_id}/bastion (log-collector stream)"
        return 1
    fi

    echo "  Downloading dump from S3..."
    local tmp_archive
    tmp_archive="$(mktemp -t cluster-images-XXXXXX.tar.gz)"
    aws s3 cp "s3://${s3_bucket}/${s3_key}" "$tmp_archive" --quiet \
        || { echo "  Failed to download dump from S3 for ${cluster_id}"; rm -f "$tmp_archive"; return 1; }

    mkdir -p "$out_dir"
    if ! tar xzf "$tmp_archive" -C "$out_dir" --strip-components=1; then
        echo "  Failed to extract dump archive for ${cluster_id}"
        rm -f "$tmp_archive"
        return 1
    fi
    rm -f "$tmp_archive"
    aws s3 rm "s3://${s3_bucket}/${s3_key}" --quiet || true

    if [[ ! -s "${out_dir}/pods.json" ]]; then
        echo "  Missing pods.json in dump for ${cluster_id}"
        return 1
    fi

    echo "==> ${cluster_id} pod dump: ${out_dir}/pods.json"
}

if [[ -z "${CLUSTER_PREFIX+set}" ]]; then
    echo "ERROR: CLUSTER_PREFIX must be set (use empty string for bare cluster names)" >&2
    exit 1
fi

PREFIX="$CLUSTER_PREFIX"
TIMESTAMP=$(date +%Y%m%d-%H%M%S)
OUTPUT_DIR="${LOG_OUTPUT_DIR:-/tmp/${PREFIX:-cluster-}images-${TIMESTAMP}}"
mkdir -p "$OUTPUT_DIR"

echo ""
echo "Collecting RC/MC pod images after e2e..."

failed=0

echo ""
if use_profile "regional"; then
    dump_pods "${PREFIX}regional" "${OUTPUT_DIR}/rc" || failed=1
else
    failed=1
fi

echo ""
if use_profile "management"; then
    mc_clusters=$(discover_mc_clusters "$PREFIX") || failed=1
    if [[ -z "${mc_clusters:-}" ]]; then
        echo "  No management clusters found matching '${PREFIX}mc*'"
        failed=1
    else
        while IFS= read -r mc_id; do
            [[ -n "$mc_id" ]] || continue
            mc_name="${mc_id#"$PREFIX"}"
            dump_pods "$mc_id" "${OUTPUT_DIR}/${mc_name}" || failed=1
        done <<< "$mc_clusters"
    fi
else
    failed=1
fi

if [[ "$failed" -ne 0 ]]; then
    echo "Cluster image dump finished with errors."
    exit 1
fi
echo "Cluster image dump complete: ${OUTPUT_DIR}"
