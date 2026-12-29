#!/usr/bin/env bash
#
# Shared utilities for ROSA Seaplane dev environment scripts.
#
# Sourced by ephemeral-env.sh, int-env.sh and stage-env.sh. Not executable on its own.
#
# Functions provided:
#   die                   — Print error and exit
#   resolve_creds         — Resolve AWS profile to static credentials
#   ensure_image          — Build CI container image if not present
#   run_openapi_ui        — Launch the local signed console as a customer
#   init_aws_config       — Create temp AWS config dir + EXIT trap
#   container_aws_role_session_name_flags — podman -e for AWS_ROLE_SESSION_NAME in e2e containers
#   write_container_config — Resolve profiles to static creds for container mount
#   bastion_run_task      — Core ECS bastion task launch and readiness logic
#   chain_exit_trap       — Chain a new EXIT handler with any existing trap
#   bastion_port_forward  — kubectl port-forward on bastion + SSM to localhost
#   bastion_port_forward_cleanup — Tear down forwards; stop owned ECS tasks only
#   require_session_manager_plugin — fail if session-manager-plugin is not on PATH

# Sourcing scripts should set these before sourcing:
#   CONTAINER_ENGINE, CI_IMAGE

die() {
    echo "Error: $*" >&2
    if [[ "${BASTION_SOFT_FAIL:-}" == "1" ]]; then
        return 1
    fi
    exit 1
}

# Resolve the base SAML credentials from a credential_process profile.
# The credential_process is not cached by the AWS CLI, so this always returns
# fresh credentials. Results are cached in-process for the given profile.
# Args: $1 = base profile name (the one with credential_process)
# Sets: _BASE_AK, _BASE_SK, _BASE_ST
resolve_base_creds() {
    local base_profile="$1"
    if [[ "${_BASE_RESOLVED_PROFILE:-}" == "$base_profile" ]]; then
        return 0
    fi
    echo "Resolving base credentials..."
    local creds creds_err
    creds_err=$(mktemp)
    creds=$(aws configure export-credentials --profile "$base_profile" --format process 2>"$creds_err") \
        || { local err; err=$(<"$creds_err"); rm -f "$creds_err"; die "Failed to resolve base credentials ($base_profile):\n$err"; }
    rm -f "$creds_err"
    _BASE_AK=$(echo "$creds" | jq -r '.AccessKeyId')
    _BASE_SK=$(echo "$creds" | jq -r '.SecretAccessKey')
    _BASE_ST=$(echo "$creds" | jq -r '.SessionToken // empty')
    _BASE_RESOLVED_PROFILE="$base_profile"
}

# Assume a role using the base SAML credentials, bypassing the CLI's profile cache.
# Reads source_profile and role_arn from the given profile config.
# Sets: _CRED_AK, _CRED_SK, _CRED_ST
resolve_creds() {
    local profile="$1"
    echo "Resolving credentials for profile $profile..."

    local role_arn base_profile
    # A profile without role_arn is a direct/credential_process profile (e.g. the
    # SAML central profile). Resolve its credentials in place rather than assuming
    # a role.
    if ! role_arn=$(aws configure get role_arn --profile "$profile" 2>/dev/null); then
        resolve_base_creds "$profile"
        _CRED_AK="$_BASE_AK"
        _CRED_SK="$_BASE_SK"
        _CRED_ST="$_BASE_ST"
        return 0
    fi
    base_profile=$(aws configure get source_profile --profile "$profile" 2>/dev/null) \
        || die "No source_profile found for profile $profile"

    resolve_base_creds "$base_profile"

    local creds creds_err
    creds_err=$(mktemp)
    local session_name="${AWS_CI_ROLE_SESSION_NAME:-seaplane-e2e}"
    creds=$(AWS_ACCESS_KEY_ID="$_BASE_AK" AWS_SECRET_ACCESS_KEY="$_BASE_SK" AWS_SESSION_TOKEN="$_BASE_ST" \
        aws sts assume-role --role-arn "$role_arn" --role-session-name "$session_name" \
        --duration-seconds 3600 --output json 2>"$creds_err") \
        || { local err; err=$(<"$creds_err"); rm -f "$creds_err"; die "Failed to assume role $role_arn:\n$err"; }
    rm -f "$creds_err"
    _CRED_AK=$(echo "$creds" | jq -r '.Credentials.AccessKeyId')
    _CRED_SK=$(echo "$creds" | jq -r '.Credentials.SecretAccessKey')
    _CRED_ST=$(echo "$creds" | jq -r '.Credentials.SessionToken')
}

# Rebuild a missing image or one that fails the caller's tool check.
ensure_image() {
    [[ -n "$CONTAINER_ENGINE" ]] \
        || die "No container engine found. Install podman or docker."

    if ! $CONTAINER_ENGINE image inspect "$CI_IMAGE" >/dev/null 2>&1 ||
        { [[ $# -gt 0 ]] && ! "$CONTAINER_ENGINE" run --rm --network=none "$CI_IMAGE" "$@" >/dev/null 2>&1; }; then
        echo "Building CI image..."
        local -a build_args=()
        [[ -n "${PROXY_CA_CERT:-}" ]] && build_args=("--build-arg" "PROXY_CA_CERT=${PROXY_CA_CERT}")
        local build_output
        if ! build_output=$($CONTAINER_ENGINE build -t "$CI_IMAGE" -f ci/Containerfile "${build_args[@]}" ci 2>&1); then
            echo "$build_output"
            die "Failed to build CI image."
        fi
    fi
}

# Create temporary AWS config directory and set up EXIT trap.
# Sets: AWS_CONFIG_FILE, AWS_SHARED_CREDENTIALS_FILE, _aws_config_dir
# Caller should write profile heredoc to $AWS_CONFIG_FILE after calling this.
init_aws_config() {
    # Sanitize inherited AWS env vars so they can't override the generated profile.
    unset AWS_PROFILE AWS_DEFAULT_PROFILE
    unset AWS_REGION AWS_DEFAULT_REGION
    unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN

    _aws_config_dir=$(mktemp -d)
    export AWS_CONFIG_FILE="$_aws_config_dir/config"
    export AWS_SHARED_CREDENTIALS_FILE="$_aws_config_dir/credentials"
    touch "$AWS_SHARED_CREDENTIALS_FILE"

    trap 'rm -rf "${_aws_config_dir:-}" "${_CONTAINER_CONFIG:-}"' EXIT
}

# The environment script supplies its shared customer and endpoint. Personal
# profiles skip the internal checkout, SAML setup and container dependencies.
run_openapi_ui() {
    local profile="$1" region="$2" api_url="$3" expected tool
    command -v go >/dev/null 2>&1 || die "Missing required tool: go"
    local api_dir="${SEAPLANE_API_DIR:-${REPO_ROOT}/../rosa-seaplane-api}"
    [[ -d "$api_dir/hack/openapi-ui" ]] \
        || die "OpenAPI UI not found in $api_dir. Check out rosa-seaplane-api alongside this repo or set SEAPLANE_API_DIR."

    # Resolve once so the console uses the checked binary even after make changes directory.
    local rosa help
    if [[ -n "${ROSA_CLI_BIN+x}" ]]; then
        rosa="$ROSA_CLI_BIN"
    else
        rosa=$(type -P rosa) || die "No rosa on PATH. Set ROSA_CLI_BIN to a seaplane-v2 build (see README.md)."
    fi
    [[ -f "$rosa" && -x "$rosa" ]] \
        || die "Cannot execute '$rosa'. Set ROSA_CLI_BIN to a seaplane-v2 build (see README.md)."
    rosa=$(realpath -- "$rosa") || die "Cannot resolve the ROSA CLI path."

    # The version number doesn't identify Seaplane builds. Probe the hidden flag
    # and check the subcommand because Cobra may return parent help on success.
    if ! help=$(env -i "$rosa" create kubeconfig --seaplane-url=https://example.invalid --help 2>/dev/null) ||
        [[ "$help" != *"rosa create kubeconfig "* ]]; then
        die "$rosa must support 'rosa create kubeconfig' with --seaplane-url. Set ROSA_CLI_BIN to a seaplane-v2 build (see README.md)."
    fi

    if [[ -n "${CUSTOMER_PROFILE:-}" || -n "${CUSTOMER_ACCOUNT_ID:-}" ]]; then
        [[ -n "${CUSTOMER_PROFILE:-}" && "${CUSTOMER_ACCOUNT_ID:-}" =~ ^[0-9]{12}$ ]] \
            || die "Set CUSTOMER_PROFILE and a 12-digit CUSTOMER_ACCOUNT_ID together"
        profile="$CUSTOMER_PROFILE"
        expected="$CUSTOMER_ACCOUNT_ID"
    else
        for tool in jq uv; do
            command -v "$tool" >/dev/null 2>&1 || die "Missing required tool: $tool"
        done
        setup_aws_config
        [[ "${CUSTOMER_ACCOUNT:-}" =~ ^[0-9]{12}$ ]] \
            || die "Missing or invalid hcp_account_id for $profile. Set CUSTOMER_PROFILE and CUSTOMER_ACCOUNT_ID to use your own account."
        expected="$CUSTOMER_ACCOUNT"
    fi

    # Keep the temporary credential_process config alive for SDK refresh. Don't
    # pass parent make overrides for the endpoint or credentials to the child.
    unset AWS_ENDPOINT_URL AWS_ENDPOINT_URL_STS
    MAKEFLAGS= ROSA_CLI_BIN="$rosa" AWS_PROFILE="$profile" AWS_REGION="$region" \
        API_URL="$api_url" EXPECTED_ACCOUNT_ID="$expected" \
        make -C "$api_dir" openapi-ui
}

# Podman/Docker -e flags so in-container e2e use the
# same stable RoleSessionName as CI (source ci/setup-aws-profiles.sh).
container_aws_role_session_name_flags() {
    local name="${AWS_CI_ROLE_SESSION_NAME:-seaplane-e2e}"
    echo "-e AWS_ROLE_SESSION_NAME=${name}"
}

# Build a container-safe AWS config file with resolved static credentials.
# credential_process won't work inside containers, so we resolve creds on the
# host and write them as static keys into a temp config file for mounting.
#
# Args: triplets of "host-profile container-profile region"
#   e.g.: write_container_config "rrp-ephemeral-rc rrp-rc us-east-1" "rrp-ephemeral-mc rrp-mc us-east-1"
#
# Sets: _CONTAINER_CONFIG, _CONTAINER_AWS_FLAGS
write_container_config() {
    local preset=false
    if [[ "$1" == --export-profiles ]]; then
        preset=true
        shift
    fi
    _CONTAINER_CONFIG=$(mktemp)
    local first=true

    local spec host_profile container_profile region
    for spec in "$@"; do
        read -r host_profile container_profile region <<< "$spec"
        if [[ "$preset" == true ]]; then
            resolve_base_creds "$host_profile"
            _CRED_AK="$_BASE_AK" _CRED_SK="$_BASE_SK" _CRED_ST="$_BASE_ST"
        else
            resolve_creds "$host_profile"
        fi

        [[ "$first" == "true" ]] || echo "" >> "$_CONTAINER_CONFIG"
        first=false

        cat >> "$_CONTAINER_CONFIG" <<EOF
[profile ${container_profile}]
aws_access_key_id = ${_CRED_AK}
aws_secret_access_key = ${_CRED_SK}
aws_session_token = ${_CRED_ST}
region = ${region}
EOF
    done

    _CONTAINER_AWS_FLAGS="-v ${_CONTAINER_CONFIG}:/tmp/aws-config:ro,z -e AWS_CONFIG_FILE=/tmp/aws-config -e AWS_SHARED_CREDENTIALS_FILE=/dev/null $(container_aws_role_session_name_flags)"
}

# Run the CI steps in the Linux test image with the selected environment's profiles.
run_ci_e2e() {
    local environment="$1" region="$2" prefix="$3"
    shift 3
    local parent="${ARTIFACT_DIR:-${REPO_ROOT}/.ephemeral-artifacts/${prefix%-}}"
    mkdir -p "$parent"
    local artifacts
    artifacts=$(mktemp -d "$(cd "$parent" && pwd)/${environment}-e2e.XXXXXX") || return 1
    echo "E2E artifacts: $artifacts"
    "$CONTAINER_ENGINE" run --rm $_CONTAINER_AWS_FLAGS \
        -v "${REPO_ROOT}/scripts/dev/run-ci-e2e.sh:/run-ci-e2e.sh:ro,z" \
        -v "${artifacts}:/artifacts:z" -e ARTIFACT_DIR=/artifacts \
        -e "E2E_ENVIRONMENT=$environment" -e "AWS_REGION=$region" -e "CLUSTER_PREFIX=$prefix" \
        -e E2E_SUITES -e E2E_SUITE_ENV -e E2E_SUITE_TIMEOUT -e OCP_IMAGE \
        -e E2E_REF -e E2E_REPO "$@" "$CI_IMAGE" bash /run-ci-e2e.sh || {
        local status=$?
        echo "E2E failed. Host artifact directory: $artifacts" >&2
        return "$status"
    }
}

# Core ECS bastion task launch and readiness logic.
# Finds or launches a bastion ECS task, then waits for the exec agent.
#
# Args: $1 = cluster_id (e.g. "eph-abc-regional" or "regional")
# Sets: ecs_cluster, task_id (exported)
bastion_run_task() {
    local cluster_id="$1"
    export ecs_cluster="${cluster_id}-bastion"
    export bastion_task_owned=false

    echo "==> Checking for running bastion tasks..."
    local existing_task
    existing_task=$(aws ecs list-tasks --cluster "$ecs_cluster" \
        --desired-status RUNNING --query 'taskArns[0]' --output text 2>/dev/null || true)

    if [[ -n "$existing_task" && "$existing_task" != "None" ]]; then
        export task_id=$(echo "$existing_task" | awk -F'/' '{print $NF}')
        echo "==> Found existing running task: $task_id"
    else
        export bastion_task_owned=true
        echo "==> No running task found, starting a new one..."

        local task_def="${cluster_id}-bastion"
        local sg_id subnets vpc_id

        sg_id=$(aws ec2 describe-security-groups \
            --filters "Name=group-name,Values=${cluster_id}-bastion" \
            --query 'SecurityGroups[0].GroupId' --output text) \
            || die "Could not find security group '${cluster_id}-bastion'."
        [[ "$sg_id" != "None" ]] \
            || die "Security group '${cluster_id}-bastion' not found."

        vpc_id=$(aws ec2 describe-security-groups \
            --group-ids "$sg_id" \
            --query 'SecurityGroups[0].VpcId' --output text)

        subnets=$(aws ec2 describe-subnets \
            --filters "Name=vpc-id,Values=${vpc_id}" "Name=tag:Name,Values=*private*" \
            --query 'Subnets[].SubnetId' --output text \
            | tr '\t' ',') \
            || die "Could not find private subnets in VPC $vpc_id."

        echo "    Task def:  $task_def"
        echo "    SG:        $sg_id"
        echo "    Subnets:   $subnets"

        local run_output
        run_output=$(AWS_PAGER="" aws ecs run-task \
            --cluster "$ecs_cluster" \
            --task-definition "$task_def" \
            --launch-type FARGATE \
            --enable-execute-command \
            --network-configuration "awsvpcConfiguration={subnets=[$subnets],securityGroups=[$sg_id],assignPublicIp=DISABLED}") \
            || die "aws ecs run-task failed."

        local failures
        failures=$(echo "$run_output" | jq -r '.failures | length')
        [[ "$failures" == "0" ]] \
            || die "run-task returned failures: $(echo "$run_output" | jq -c '.failures')"

        export task_id=$(echo "$run_output" | jq -r '.tasks[0].taskArn' | awk -F'/' '{print $NF}')
    fi

    echo "==> Waiting for task to be running..."
    aws ecs wait tasks-running --cluster "$ecs_cluster" --tasks "$task_id"

    echo "==> Waiting for execute command agent..."
    local agent_status=""
    for i in $(seq 1 30); do
        agent_status=$(aws ecs describe-tasks \
            --cluster "$ecs_cluster" --tasks "$task_id" --output json \
            | jq -r '.tasks[0].containers[] | select(.name=="bastion") | .managedAgents[] | select(.name=="ExecuteCommandAgent") | .lastStatus' 2>/dev/null || true)
        if [[ "$agent_status" == "RUNNING" ]]; then
            break
        fi
        sleep 2
    done
    [[ "$agent_status" == "RUNNING" ]] \
        || die "Execute command agent did not become ready (status: ${agent_status:-unknown})"
}

# CI image installs the plugin in ci/Containerfile; local dev should use `make check-session-manager-plugin`.
require_session_manager_plugin() {
    if command -v session-manager-plugin >/dev/null 2>&1; then
        return 0
    fi
    local dir
    for dir in /usr/local/sessionmanagerplugin/bin /usr/bin /usr/local/bin; do
        if [[ -n "${dir}" && -x "${dir}/session-manager-plugin" ]]; then
            export PATH="${dir}:${PATH}"
            return 0
        fi
    done
    die "session-manager-plugin not found (required for SSM port-forward; see ci/Containerfile or https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-install-plugin.html)"
}

# Register cleanup_fn as the EXIT handler and chain the previously-registered trap.
chain_exit_trap() {
    local fn="$1"
    _chain_exit_prev=$(trap -p EXIT | sed "s/^trap -- '//;s/' EXIT$//")
    trap "${fn}; eval \"\$_chain_exit_prev\"" EXIT
}

# PIDs and ECS context set by bastion_port_forward (read by bastion_port_forward_cleanup).
BASTION_PF_PIDS=()

# Stop local forwarding processes and stop the bastion task only when this caller launched it.
bastion_port_forward_cleanup() {
    local pid
    for pid in ${BASTION_PF_PIDS[@]+"${BASTION_PF_PIDS[@]}"}; do
        pkill -P "${pid}" -f session-manager-plugin 2>/dev/null || true
        kill "${pid}" 2>/dev/null || true
        wait "${pid}" 2>/dev/null || true
    done
    BASTION_PF_PIDS=()

    if [[ -n "${ecs_cluster:-}" && -n "${task_id:-}" ]]; then
        aws ecs execute-command --cluster "${ecs_cluster}" --task "${task_id}" --container bastion \
            --interactive --command "pkill -f 'kubectl.port-forward' || true" &>/dev/null || true
        if [[ "${bastion_task_owned:-false}" == "true" ]]; then
            aws ecs stop-task --cluster "${ecs_cluster}" --task "${task_id}" &>/dev/null || true
            bastion_task_owned=false
        fi
    fi
}

# Feed the ECS Exec session one line of client input each minute.
_bastion_port_forward_heartbeat() {
    local sleep_pid=""
    trap 'if [[ -n "${sleep_pid}" ]]; then kill "${sleep_pid}" 2>/dev/null || true; fi; exit 0' TERM
    while true; do
        sleep 60 &
        sleep_pid=$!
        wait "${sleep_pid}" || return
        sleep_pid=""
        printf '\n' || return
    done
}

# Bastion kubectl port-forward + SSM tunnel to localhost.
# Args: cluster_id k8s_namespace k8s_service k8s_service_port remote_port local_port
bastion_port_forward() {
    local cluster_id="$1" k8s_ns="$2" k8s_svc="$3" k8s_svc_port="$4" remote_port="$5" local_port="$6"

    require_session_manager_plugin

    BASTION_PF_PIDS=()

    bastion_run_task "${cluster_id}"

    local runtime_id target
    runtime_id=$(aws ecs describe-tasks --cluster "${ecs_cluster}" --tasks "${task_id}" \
        --query 'tasks[0].containers[?name==`bastion`].runtimeId | [0]' --output text)
    if [[ -z "${runtime_id}" || "${runtime_id}" == "None" ]]; then
        die "runtime_id not found for bastion task ${task_id} in cluster ${ecs_cluster}"
    fi
    target="ecs:${ecs_cluster}_${task_id}_${runtime_id}"

    echo "==> Cleaning up stale port-forwards on bastion..."
    aws ecs execute-command --cluster "${ecs_cluster}" --task "${task_id}" --container bastion \
        --interactive --command "pkill -f 'kubectl.port-forward' || true" &>/dev/null || true
    sleep 2

    echo "==> [bastion] kubectl port-forward svc/${k8s_svc} ${remote_port}:${k8s_svc_port} -n ${k8s_ns}"
    local forward_script='
        kubectl "$@" </dev/null &
        forward_pid=$!
        trap "kill $forward_pid 2>/dev/null || true; wait $forward_pid 2>/dev/null || true" EXIT
        trap "exit 1" HUP INT TERM
        while IFS= read -r heartbeat; do
            kill -0 "$forward_pid" || exit 1
        done
    '
    local forward_args
    printf -v forward_args ' %q' port-forward -n "${k8s_ns}" --address 0.0.0.0 -- \
        "svc/${k8s_svc}" "${remote_port}:${k8s_svc_port}"

    {
        # Capture the process substitution PID before starting the AWS CLI.
        BASTION_PF_PIDS+=("$!")
        aws ecs execute-command --cluster "${ecs_cluster}" --task "${task_id}" --container bastion \
            --interactive --command "sh -c '${forward_script}' sh${forward_args}" \
            <&3 3<&- >/dev/null 2>&1 &
        BASTION_PF_PIDS+=("$!")
    } 3< <(_bastion_port_forward_heartbeat)

    echo "==> Waiting for kubectl port-forward to be ready..."
    sleep 5

    echo "==> [local] SSM forwarding localhost:${local_port} -> bastion:${remote_port}"
    aws ssm start-session \
        --target "${target}" \
        --document-name AWS-StartPortForwardingSession \
        --parameters "{\"portNumber\":[\"${remote_port}\"],\"localPortNumber\":[\"${local_port}\"]}" \
        >/dev/null 2>&1 &
    BASTION_PF_PIDS+=("$!")
}
