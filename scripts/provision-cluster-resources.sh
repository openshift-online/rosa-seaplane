#!/usr/bin/env bash
# Cluster lifecycle provisioner: creates/updates/deletes the CodeBuild worker and
# matching CodePipeline for each RC/MC cluster.
#
# With no arguments, processes every rendered cluster in the environment. The
# explicit create/delete commands provide the same per-cluster contract for the
# MC autoscaler.
#
# Required environment variables:
#   ENVIRONMENT          - Target environment (e.g., staging, production)
#   GITHUB_REPOSITORY    - GitHub repository in owner/name format
#   GITHUB_BRANCH        - GitHub branch to track
#   GITHUB_CONNECTION_ARN - resolved CodeStar connection ARN from bootstrap
#   RC_CODEBUILD_ROLE_ARN - ARN of the centrally-managed RC CodeBuild role
#   MC_CODEBUILD_ROLE_ARN - ARN of the shared MC CodeBuild role
#   CODEPIPELINE_ROLE_ARN - ARN of the shared cluster CodePipeline role
#   PIPELINE_ARTIFACT_BUCKET - S3 bucket used by cluster CodePipelines

set -euo pipefail
trap 'echo "FAILED: line $LINENO, exit code $?" >&2' ERR

echo "Provisioning cluster CodeBuild and CodePipeline resources for ${ENVIRONMENT:-staging}"

# Match the conditional FIPS endpoint policy of the Terraform-managed pipelines
# these CodeBuild/CodePipeline API calls replace. Other AWS calls keep their
# service-specific endpoint configuration.
aws_cluster_pipeline() {
    local region="${AWS_REGION:-${AWS_DEFAULT_REGION:-}}"
    local use_fips=false
    [[ "$region" == us-* ]] && use_fips=true
    AWS_USE_FIPS_ENDPOINT="$use_fips" aws "$@"
}

sha256_stdin() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256
    else
        echo "ERROR: sha256sum or shasum is required" >&2
        return 127
    fi
}

# ──────────────────────────────────────────────────────────────────────────────
# Helper Functions (preserved from original)
# ──────────────────────────────────────────────────────────────────────────────

# Central account state is initialized lazily so explicit help/delete command
# parsing does not require an unrelated STS call.
CENTRAL_ACCOUNT_ID="${CENTRAL_ACCOUNT_ID:-}"
TF_STATE_BUCKET="${TF_STATE_BUCKET:-}"

init_central_state() {
    if [ -z "$CENTRAL_ACCOUNT_ID" ]; then
        if ! CENTRAL_ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text); then
            echo "ERROR: Failed to resolve the central AWS account ID" >&2
            return 1
        fi
        if [ -z "$CENTRAL_ACCOUNT_ID" ] || [ "$CENTRAL_ACCOUNT_ID" = "None" ]; then
            echo "ERROR: AWS returned an empty central account ID" >&2
            return 1
        fi
    fi
    if [ -z "$TF_STATE_BUCKET" ]; then
        TF_STATE_BUCKET="terraform-state-${CENTRAL_ACCOUNT_ID}"
    fi
}

# The environment hosted zone is created and owned externally (by the
# rosa-seaplane-internal control account). Here we only look it up by name so
# the regional cluster provisioner can delegate into it.
resolve_environment_hosted_zone() {
    local region_deployment="$1"
    local config_file="deploy/${ENVIRONMENT}/${region_deployment}/pipeline-provisioner-inputs/terraform.json"
    local zone_name hosted_zones

    ENVIRONMENT_DOMAIN=""
    ENVIRONMENT_HOSTED_ZONE_ID=""
    [[ -f "$config_file" ]] || return 0

    ENVIRONMENT_DOMAIN=$(jq -r '.domain // empty' "$config_file") || return 1
    [[ -n "$ENVIRONMENT_DOMAIN" ]] || return 0

    zone_name="${ENVIRONMENT_DOMAIN%.}."
    if ! hosted_zones=$(aws route53 list-hosted-zones-by-name \
        --dns-name "$zone_name" --output json --no-cli-pager); then
        echo "ERROR: Failed to look up Route 53 zone $zone_name" >&2
        return 1
    fi
    ENVIRONMENT_HOSTED_ZONE_ID=$(jq -r --arg name "$zone_name" \
        '[.HostedZones[]? | select(.Name == $name and .Config.PrivateZone == false) | .Id][0] // empty' \
        <<< "$hosted_zones") || return 1
    if [[ -z "$ENVIRONMENT_HOSTED_ZONE_ID" ]]; then
        echo "ERROR: No public Route 53 hosted zone found for $zone_name" >&2
        echo "       The environment zone must be provisioned by rosa-seaplane-internal first." >&2
        return 1
    fi
    ENVIRONMENT_HOSTED_ZONE_ID="${ENVIRONMENT_HOSTED_ZONE_ID##*/}"

    export ENVIRONMENT_DOMAIN ENVIRONMENT_HOSTED_ZONE_ID
}

# Save central credentials for account switching
_CENTRAL_AWS_ACCESS_KEY_ID="${AWS_ACCESS_KEY_ID:-}"
_CENTRAL_AWS_SECRET_ACCESS_KEY="${AWS_SECRET_ACCESS_KEY:-}"
_CENTRAL_AWS_SESSION_TOKEN="${AWS_SESSION_TOKEN:-}"

# Track which target accounts have had state buckets bootstrapped
BOOTSTRAPPED_ACCOUNTS=""

# Bootstrap state bucket in a target account (idempotent)
bootstrap_target_state_bucket() {
    local target_account_id="$1"
    local target_region="$2"

    init_central_state || return 1

    if echo "$BOOTSTRAPPED_ACCOUNTS" | grep -q "|${target_account_id}|"; then
        echo "State bucket already bootstrapped for account $target_account_id (skipping)"
        return 0
    fi

    if [ "$target_account_id" = "$CENTRAL_ACCOUNT_ID" ]; then
        ./scripts/bootstrap-state.sh "$target_region" || return 1
    else
        local admin_role="${CHILD_ADMIN_ROLE_NAME:-OrganizationAccountAccessRole}"
        local creds
        if ! creds=$(aws sts assume-role \
            --role-arn "arn:aws:iam::${target_account_id}:role/${admin_role}" \
            --role-session-name "bootstrap-state-${target_account_id}" \
            --query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' \
            --output text 2>&1); then
            echo "ERROR: Failed to assume ${admin_role} role in account $target_account_id"
            echo "Error: $creds"
            return 1
        fi

        if ! AWS_ACCESS_KEY_ID=$(echo "$creds" | awk '{print $1}') \
            AWS_SECRET_ACCESS_KEY=$(echo "$creds" | awk '{print $2}') \
            AWS_SESSION_TOKEN=$(echo "$creds" | awk '{print $3}') \
            ./scripts/bootstrap-state.sh "$target_region"; then
            echo "ERROR: Failed to bootstrap Terraform state in account $target_account_id" >&2
            return 1
        fi
    fi

    BOOTSTRAPPED_ACCOUNTS="${BOOTSTRAPPED_ACCOUNTS}|${target_account_id}|"
}

# Resolve SSM parameter if value starts with "ssm://"
resolve_ssm_param() {
    local value="$1"
    local region="${2:-${AWS_REGION}}"
    if [[ "$value" == ssm://* ]]; then
        local param_name="${value#ssm://}"
        aws ssm get-parameter \
            --name "$param_name" \
            --with-decryption \
            --query 'Parameter.Value' \
            --output text \
            --region "${region}" \
            --no-cli-pager
    else
        echo "$value"
    fi
}

# ──────────────────────────────────────────────────────────────────────────────
# Resource specification and lifecycle functions
# ──────────────────────────────────────────────────────────────────────────────

# Generate CodeBuild project spec JSON (deterministic jq output for hashing)
# Args: cluster_type (regional|management) [followed by config vars via env]
generate_project_spec() {
    local cluster_type="$1"
    local project_name="$2"
    local service_role_arn="$3"
    local buildspec_path="$4"
    local timeout_minutes="$5"

    # Build environment variables array
    local env_vars='[]'
    env_vars=$(jq -n \
        --arg github_repo "$GITHUB_REPOSITORY" \
        --arg github_branch "$GITHUB_BRANCH" \
        --arg environment "$ENVIRONMENT" \
        --arg github_conn_arn "$GITHUB_CONNECTION_ARN" \
        --arg platform_image "$PLATFORM_IMAGE" \
        --arg target_account_id "${TARGET_ACCOUNT_ID:-}" \
        --arg target_region "${AWS_REGION:-us-east-1}" \
        --arg child_admin_role "${CHILD_ADMIN_ROLE_NAME:-OrganizationAccountAccessRole}" \
        --arg repo_url "https://github.com/$GITHUB_REPOSITORY.git" \
        --arg repo_branch "$GITHUB_BRANCH" \
        '[
            {name: "GITHUB_REPOSITORY", value: $github_repo, type: "PLAINTEXT"},
            {name: "GITHUB_BRANCH", value: $github_branch, type: "PLAINTEXT"},
            {name: "ENVIRONMENT", value: $environment, type: "PLAINTEXT"},
            {name: "GITHUB_CONNECTION_ARN", value: $github_conn_arn, type: "PLAINTEXT"},
            {name: "PLATFORM_IMAGE", value: $platform_image, type: "PLAINTEXT"},
            {name: "TARGET_ACCOUNT_ID", value: $target_account_id, type: "PLAINTEXT"},
            {name: "TARGET_REGION", value: $target_region, type: "PLAINTEXT"},
            {name: "CHILD_ADMIN_ROLE_NAME", value: $child_admin_role, type: "PLAINTEXT"},
            {name: "REPOSITORY_URL", value: $repo_url, type: "PLAINTEXT"},
            {name: "REPOSITORY_BRANCH", value: $repo_branch, type: "PLAINTEXT"}
        ]')

    # Add cluster-type-specific env vars
    if [ "$cluster_type" = "regional" ] && [ -n "${ENVIRONMENT_HOSTED_ZONE_ID:-}" ]; then
        env_vars=$(echo "$env_vars" | jq \
            --arg regional_id "${REGIONAL_ID:-}" \
            --arg zone_id "${ENVIRONMENT_HOSTED_ZONE_ID:-}" \
            '. + [
                {name: "REGIONAL_ID", value: $regional_id, type: "PLAINTEXT"},
                {name: "ENVIRONMENT_HOSTED_ZONE_ID", value: $zone_id, type: "PLAINTEXT"}
            ]')
    elif [ "$cluster_type" = "regional" ]; then
        env_vars=$(echo "$env_vars" | jq \
            --arg regional_id "${REGIONAL_ID:-}" \
            '. + [{name: "REGIONAL_ID", value: $regional_id, type: "PLAINTEXT"}]')
    elif [ "$cluster_type" = "management" ]; then
        env_vars=$(echo "$env_vars" | jq \
            --arg management_id "${MANAGEMENT_ID:-}" \
            '. + [{name: "MANAGEMENT_ID", value: $management_id, type: "PLAINTEXT"}]')
    fi

    # Generate the full project spec (keys sorted for deterministic hash)
    jq -n -S \
        --arg name "$project_name" \
        --arg role_arn "$service_role_arn" \
        --arg image "$PLATFORM_IMAGE" \
        --arg buildspec "$buildspec_path" \
        --argjson timeout "$timeout_minutes" \
        --arg github_repo "$GITHUB_REPOSITORY" \
        --arg github_branch "$GITHUB_BRANCH" \
        --arg github_conn_arn "$GITHUB_CONNECTION_ARN" \
        --arg log_group "/aws/codebuild/${CODEPIPELINE_ROLE_ARN##*/}/${cluster_type}" \
        --argjson env_vars "$env_vars" \
        '{
            name: $name,
            serviceRole: $role_arn,
            artifacts: {type: "CODEPIPELINE"},
            environment: {
                type: "LINUX_CONTAINER",
                image: $image,
                computeType: "BUILD_GENERAL1_SMALL",
                imagePullCredentialsType: "SERVICE_ROLE",
                privilegedMode: false,
                environmentVariables: $env_vars
            },
            source: {
                type: "CODEPIPELINE",
                buildspec: $buildspec
            },
            logsConfig: {
                cloudWatchLogs: {status: "ENABLED", groupName: $log_group}
            },
            timeoutInMinutes: $timeout,
            concurrentBuildLimit: 1
        }'
}

# Compute hash1 (SHA256 of spec with .tags stripped)
compute_spec_hash() {
    local spec="$1"
    printf '%s\n' "$spec" | jq -S 'del(.tags)' | sha256_stdin | awk '{print $1}'
}

generate_pipeline_file_paths() {
    local cluster_type="$1"
    local env="$2"
    local region_deployment="$3"
    local cluster_id="${4:-}"

    if [ "$cluster_type" = "regional" ]; then
        jq -n \
            --arg env "$env" \
            --arg region "$region_deployment" \
            '[
                ("deploy/" + $env + "/" + $region + "/{pipeline-regional-cluster-inputs/**,argocd-values-regional-cluster.yaml,argocd-bootstrap-regional-cluster/**}"),
                "scripts/{pipeline-common/**,buildspec/bootstrap-argocd-rc.sh,buildspec/provision-cluster.sh,buildspec/provision-infra-rc.sh,buildspec/wait-for-regional-api.sh}",
                "terraform/config/{codebuild-regional-cluster/buildspec-combined.yml,regional-cluster/**,account-access-dynamodb-provisioning/**}",
                "terraform/modules/{vpc,eks-cluster,ecs-bootstrap,bastion,api-gateway,sre-ui-alb,rhobs-api-gateway,dns-zone-operator,authz,zoa,zoa-lambda}/**",
                "terraform/modules/{zoa-access,seaplane-db,elasticache-valkey,cloudwatch-exporter,aws-load-balancer-controller,regional-oidc,regional-login-oidc,grafana-cloudwatch-logs,cloudtrail}/**",
                "terraform/modules/{pagerduty-service,sns-alerting,thanos-infrastructure,loki-infrastructure,account-access-dynamodb}/**"
            ]'
    elif [ "$cluster_type" = "management" ]; then
        jq -n \
            --arg env "$env" \
            --arg region "$region_deployment" \
            --arg mc_id "$cluster_id" \
            '[
                ("deploy/" + $env + "/" + $region + "/{pipeline-management-cluster-" + $mc_id + "-inputs/**,argocd-values-management-cluster.yaml,argocd-bootstrap-management-cluster/**}"),
                "scripts/{pipeline-common/**,buildspec/bootstrap-argocd-mc.sh,buildspec/provision-cluster.sh,buildspec/provision-infra-mc.sh,buildspec/provision-kube-applier-dynamodb.sh,buildspec/provision-mc-zoa-target-ssm.sh,buildspec/register.sh}",
                "terraform/config/{codebuild-management-cluster/buildspec-combined.yml,management-cluster/**,kube-applier-dynamodb-provisioning/**,mc-zoa-target-ssm-provisioning/**}",
                "terraform/modules/{vpc,eks-cluster,ecs-bootstrap,bastion,zoa-lambda,dns-pod-identity,hypershift-oidc,prometheus-remote-write,loki-log-forwarder,cloudwatch-exporter,grafana-cloudwatch-logs,kube-applier,kube-applier-dynamodb}/**"
            ]'
    fi
}

pipeline_name_for_project() {
    echo "${1}-pipeline"
}

generate_pipeline_spec() {
    local cluster_type="$1"
    local pipeline_name="$2"
    local project_name="$3"
    local cluster_id="$4"
    local region_deployment="$5"
    local push_triggers_enabled="${ENABLE_CODEPIPELINE_PUSH_TRIGGERS:-true}"
    local service_name="rosa-seaplane"
    local file_paths

    if [[ "$push_triggers_enabled" != "true" && "$push_triggers_enabled" != "false" ]]; then
        echo "ERROR: ENABLE_CODEPIPELINE_PUSH_TRIGGERS must be true or false" >&2
        return 1
    fi

    file_paths=$(generate_pipeline_file_paths "$cluster_type" "$ENVIRONMENT" "$region_deployment" "$cluster_id")

    jq -n -S \
        --arg name "$pipeline_name" \
        --arg role "$CODEPIPELINE_ROLE_ARN" \
        --arg bucket "$PIPELINE_ARTIFACT_BUCKET" \
        --arg connection "$GITHUB_CONNECTION_ARN" \
        --arg repository "$GITHUB_REPOSITORY" \
        --arg branch "$GITHUB_BRANCH" \
        --arg project "$project_name" \
        --arg service_name "$service_name" \
        --argjson file_paths "$file_paths" \
        --argjson push_triggers_enabled "$push_triggers_enabled" \
        --arg cluster_type "$cluster_type" \
        '{pipeline: (
          {
            name: $name,
            roleArn: $role,
            pipelineType: "V2",
            executionMode: "SUPERSEDED",
            artifactStore: {type: "S3", location: $bucket},
            triggers: (if $push_triggers_enabled then [{
              providerType: "CodeStarSourceConnection",
              gitConfiguration: {
                sourceActionName: "Source",
                push: [{
                  branches: {includes: [$branch]},
                  filePaths: {includes: $file_paths}
                }]
              }
            }] else [] end),
            stages: [
              {
                name: "Source",
                actions: [{
                  name: "Source",
                  actionTypeId: {category: "Source", owner: "AWS", provider: "CodeStarSourceConnection", version: "1"},
                  configuration: {
                    ConnectionArn: $connection,
                    FullRepositoryId: $repository,
                    BranchName: $branch,
                    DetectChanges: "false",
                    # CODEBUILD_CLONE_REF: hand CodeBuild a full git clone (with
                    # .git) instead of the default CODE_ZIP archive, so the
                    # buildspec can run git commands — the environment pinning
                    # checkout (git checkout <pinned_revision>) depends on it.
                    # The CodeBuild service roles need
                    # codestar-connections:UseConnection for the clone (see
                    # terraform/config/central-account-bootstrap/*-codebuild-role.tf).
                    OutputArtifactFormat: "CODEBUILD_CLONE_REF"
                  },
                  outputArtifacts: [{name: "source_output"}],
                  runOrder: 1
                }]
              },
              {
                name: "Build",
                actions: [{
                  name: "Apply",
                  actionTypeId: {category: "Build", owner: "AWS", provider: "CodeBuild", version: "1"},
                  configuration: {
                    ProjectName: $project,
                    EnvironmentVariables: "[{\"name\":\"IS_DESTROY\",\"value\":\"#{variables.IS_DESTROY}\",\"type\":\"PLAINTEXT\"}]"
                  },
                  inputArtifacts: [{name: "source_output"}],
                  runOrder: 1
                }]
              }
            ]
          }
          + {
              variables: [{name: "IS_DESTROY", defaultValue: "false"}]
            }
        ),
        tags: [{key: "service-name", value: $service_name}]}'
}

# AWS returns optional empty collections that are absent from create requests.
normalize_pipeline_spec() {
    jq -S 'del(.version) | walk(
        if type == "object" then
            with_entries(select(.value != null and .value != [] and .value != {}))
        else . end
    )'
}

# Apply the common service tag to an existing pipeline without changing any
# unrelated tags or its execution configuration. TagResource is idempotent, so
# it also repairs a missing or stale service-name value on every upsert.
reconcile_pipeline_service_tag() {
    local pipeline_arn="$1"
    local service_name="rosa-seaplane"
    local service_tags

    if [[ -z "$pipeline_arn" || "$pipeline_arn" == "None" ]]; then
        echo "ERROR: Could not resolve CodePipeline ARN for service tag reconciliation" >&2
        return 1
    fi

    service_tags=$(jq -cn --arg service_name "$service_name" '[{key: "service-name", value: $service_name}]') || return 1
    if ! aws_cluster_pipeline codepipeline tag-resource \
        --resource-arn "$pipeline_arn" \
        --tags "$service_tags" \
        --no-cli-pager >/dev/null; then
        echo "ERROR: Failed to apply service-name tag to CodePipeline $pipeline_arn" >&2
        return 1
    fi
    echo "✓ CodePipeline service-name tag reconciled: $pipeline_arn"
}

upsert_pipeline() {
    local cluster_type="$1"
    local project_name="$2"
    local cluster_id="$3"
    local region_deployment="$4"
    local pipeline_name
    pipeline_name=$(pipeline_name_for_project "$project_name")
    local spec pipeline_spec
    spec=$(generate_pipeline_spec "$cluster_type" "$pipeline_name" "$project_name" "$cluster_id" "$region_deployment") || return 1
    pipeline_spec=$(jq '{pipeline}' <<< "$spec") || return 1

    if aws_cluster_pipeline codepipeline get-pipeline --name "$pipeline_name" --query 'pipeline.name' --output text --no-cli-pager 2>/dev/null | grep -qx "$pipeline_name"; then
        local current_response current_spec current_normalized desired_normalized active_count pipeline_arn
        current_response=$(aws_cluster_pipeline codepipeline get-pipeline --name "$pipeline_name" --output json --no-cli-pager) || return 1
        current_spec=$(jq -c '.pipeline' <<< "$current_response") || return 1
        pipeline_arn=$(jq -r '.metadata.pipelineArn // empty' <<< "$current_response") || return 1
        reconcile_pipeline_service_tag "$pipeline_arn" || return 1
        current_normalized=$(normalize_pipeline_spec <<< "$current_spec") || return 1
        desired_normalized=$(jq '.pipeline' <<< "$spec" | normalize_pipeline_spec) || return 1

        if [[ "$current_normalized" == "$desired_normalized" ]]; then
            echo "✓ CodePipeline unchanged: $pipeline_name"
            return 0
        fi

        if ! active_count=$(aws_cluster_pipeline codepipeline list-pipeline-executions \
            --pipeline-name "$pipeline_name" \
            --max-results 100 \
            --output json \
            --no-cli-pager | jq -e '[.pipelineExecutionSummaries[]? | select(.status == "InProgress" or .status == "Stopping" or .status == "Queued")] | length'); then
            echo "ERROR: Failed to list executions for $pipeline_name; cannot safely update" >&2
            return 1
        fi
        if (( active_count > 0 )); then
            local current_core desired_core
            current_core=$(jq 'del(.triggers)' <<< "$current_normalized") || return 1
            desired_core=$(jq 'del(.triggers)' <<< "$desired_normalized") || return 1
            if [[ "$current_core" != "$desired_core" ]]; then
                echo "ERROR: CodePipeline $pipeline_name has an active execution and non-trigger settings changed; update would stop that execution. Wait for it to finish, then resume provisioning." >&2
                return 1
            fi
            echo "ERROR: CodePipeline $pipeline_name has an active execution and its push-trigger settings changed. Wait for it to finish, then resume provisioning to apply the trigger update." >&2
            return 1
        fi

        if ! aws_cluster_pipeline codepipeline update-pipeline --cli-input-json "$pipeline_spec" --no-cli-pager >/dev/null; then
            echo "ERROR: Failed to update CodePipeline $pipeline_name" >&2
            return 1
        fi
        echo "✓ CodePipeline updated: $pipeline_name"
    else
        if ! aws_cluster_pipeline codepipeline create-pipeline --cli-input-json "$spec" --no-cli-pager >/dev/null; then
            echo "ERROR: Failed to create CodePipeline $pipeline_name" >&2
            return 1
        fi
        echo "✓ CodePipeline created: $pipeline_name"
    fi
}

# Compare only fields managed here; AWS adds defaults and response metadata.
normalize_project_spec() {
    jq -S '{
        name, serviceRole,
        artifacts: {type: .artifacts.type},
        environment: (.environment | {
            type, image, computeType, imagePullCredentialsType, privilegedMode,
            environmentVariables: (.environmentVariables | sort_by(.name))
        }),
        source: (.source | {type, buildspec}),
        logsConfig: {cloudWatchLogs: (.logsConfig.cloudWatchLogs | {status, groupName})},
        timeoutInMinutes, concurrentBuildLimit
    }'
}

# Reconcile project configuration and ownership before starting its pipeline.
upsert_project() {
    local cluster_type="$1"
    local project_name="$2"
    local service_role_arn="$3"
    local buildspec_path="$4"
    local timeout_minutes="$5"
    local cluster_id="$6"
    local region_deployment="${REGION_DEPLOYMENT:?REGION_DEPLOYMENT not set}"
    local scope="${CODEPIPELINE_ROLE_ARN:?CODEPIPELINE_ROLE_ARN not set}"
    local service_name="rosa-seaplane"

    echo "Upserting CodeBuild project: $project_name ($cluster_type)"
    local spec desired_hash existing_project existing_scope tags desired_normalized current_normalized
    spec=$(generate_project_spec "$cluster_type" "$project_name" "$service_role_arn" "$buildspec_path" "$timeout_minutes") || return 1
    desired_hash=$(compute_spec_hash "$spec") || return 1
    if ! existing_project=$(aws_cluster_pipeline codebuild batch-get-projects \
        --names "$project_name" --query 'projects[0]' --output json --no-cli-pager); then
        echo "ERROR: Failed to read CodeBuild project $project_name" >&2
        return 1
    fi

    existing_scope=$(jq -r '[.tags[]? | select(.key == "ProvisioningScope") | .value][0] // empty' <<< "$existing_project") || return 1
    if [[ -n "$existing_scope" && "$existing_scope" != "$scope" ]]; then
        echo "ERROR: CodeBuild project $project_name belongs to a different provisioning scope" >&2
        return 1
    fi
    if [[ -z "$existing_scope" && "$(jq -r '.name // empty' <<< "$existing_project")" == "$project_name" &&
          "$(jq -r '.serviceRole // empty' <<< "$existing_project")" != "$service_role_arn" ]]; then
        echo "ERROR: Refusing to adopt untagged CodeBuild project $project_name with a different service role" >&2
        return 1
    fi
    # Preserve unrelated tags while repairing owned tags and applying the common service tag.
    tags=$(jq --arg scope "$scope" --arg hash "$desired_hash" --arg service_name "$service_name" '
        [(.tags // [])[] | select(.key != "ProvisioningScope" and .key != "DefinitionHash" and .key != "service-name")]
        + [
            {key: "ProvisioningScope", value: $scope},
            {key: "DefinitionHash", value: $hash},
            {key: "service-name", value: $service_name}
          ]
        | sort_by(.key)
    ' <<< "$existing_project") || return 1
    spec=$(jq --argjson tags "$tags" '.tags = $tags' <<< "$spec") || return 1

    if [[ "$(jq -r '.name // empty' <<< "$existing_project")" == "$project_name" ]]; then
        current_normalized=$(normalize_project_spec <<< "$existing_project") || return 1
        desired_normalized=$(normalize_project_spec <<< "$spec") || return 1
        if [[ "$current_normalized" != "$desired_normalized" ]]; then
            aws_cluster_pipeline codebuild update-project --cli-input-json "$spec" --no-cli-pager >/dev/null || return 1
            echo "CodeBuild project configuration updated: $project_name"
        elif [[ "$(jq -S '(.tags // []) | sort_by(.key)' <<< "$existing_project")" != "$(jq -S . <<< "$tags")" ]]; then
            aws_cluster_pipeline codebuild update-project --name "$project_name" --tags "$tags" --no-cli-pager >/dev/null || return 1
            echo "CodeBuild project tags repaired: $project_name"
        else
            echo "CodeBuild project unchanged: $project_name"
        fi
    else
        aws_cluster_pipeline codebuild create-project --cli-input-json "$spec" --no-cli-pager >/dev/null || return 1
        echo "CodeBuild project created: $project_name"
    fi

    # CreatePipeline starts its own Day-1 execution. Ownership must be in place
    # before that execution uses the pipeline role's tag-scoped permissions.
    upsert_pipeline "$cluster_type" "$project_name" "$cluster_id" "$region_deployment"
}

# Delete a CodeBuild project (idempotent)
delete_project() {
    local project_name="$1"

    echo "═══ Deleting CodePipeline and CodeBuild project: $project_name ═══"

    local pipeline_name deletion_error
    pipeline_name=$(pipeline_name_for_project "$project_name")
    if deletion_error=$(aws_cluster_pipeline codepipeline delete-pipeline --name "$pipeline_name" --no-cli-pager 2>&1); then
        echo "✓ CodePipeline deleted: $pipeline_name"
    elif [[ "$deletion_error" == *"(PipelineNotFoundException)"* ]]; then
        echo "CodePipeline does not exist: $pipeline_name"
    else
        echo "ERROR: Failed to delete CodePipeline $pipeline_name: $deletion_error" >&2
        return 1
    fi

    # Delete project (idempotent)
    if deletion_error=$(aws_cluster_pipeline codebuild delete-project --name "$project_name" --no-cli-pager 2>&1); then
        echo "✓ Project deleted"
    elif [[ "$deletion_error" == *"(ResourceNotFoundException)"* ]]; then
        echo "CodeBuild project does not exist: $project_name"
    else
        echo "ERROR: Failed to delete CodeBuild project $project_name: $deletion_error" >&2
        return 1
    fi
}

validate_environment() {
    if [[ -z "$ENVIRONMENT" || ! "$ENVIRONMENT" =~ ^[A-Za-z0-9._-]+$ ]]; then
        echo "ERROR: ENVIRONMENT is empty or contains invalid characters: '${ENVIRONMENT}'" >&2
        return 1
    fi
}

validate_child_admin_role() {
    local role_name="$1"

    if [[ "$role_name" != "OrganizationAccountAccessRole" && "$role_name" != "rosa-seaplane-account-admin" ]]; then
        echo "ERROR: Invalid child_admin_role_name: '${role_name}'" >&2
        return 1
    fi
}

load_cluster_config() {
    local cluster_type="$1"
    local config_path="$2"
    local region_deployment="$3"

    if [ ! -f "$config_path" ]; then
        echo "ERROR: Cluster config does not exist: $config_path" >&2
        return 1
    fi

    if ! AWS_REGION=$(jq -er '.region // .target_region // "us-east-1"' "$config_path"); then
        echo "ERROR: Could not read region from $config_path" >&2
        return 1
    fi
    if [ -z "$AWS_REGION" ]; then
        echo "ERROR: region must not be empty in $config_path" >&2
        return 1
    fi
    if ! TARGET_ACCOUNT_ID=$(jq -er '.account_id // empty' "$config_path"); then
        echo "ERROR: account_id must be provided in $config_path" >&2
        return 1
    fi
    if ! TARGET_ACCOUNT_ID=$(resolve_ssm_param "$TARGET_ACCOUNT_ID" "$AWS_REGION"); then
        echo "ERROR: Failed to resolve account_id from $config_path" >&2
        return 1
    fi
    if ! CHILD_ADMIN_ROLE_NAME=$(jq -er '.child_admin_role_name // "OrganizationAccountAccessRole"' "$config_path"); then
        echo "ERROR: Could not read child_admin_role_name from $config_path" >&2
        return 1
    fi

    validate_child_admin_role "$CHILD_ADMIN_ROLE_NAME" || return 1

    if [ -z "$TARGET_ACCOUNT_ID" ]; then
        echo "ERROR: account_id must be provided in $config_path" >&2
        return 1
    fi
    if [[ ! "$TARGET_ACCOUNT_ID" =~ ^[0-9]{12}$ ]]; then
        echo "ERROR: account_id must resolve to a 12-digit AWS account ID in $config_path" >&2
        return 1
    fi

    if [ "$cluster_type" = "regional" ]; then
        if ! REGIONAL_ID=$(jq -er '.regional_id // empty' "$config_path"); then
            echo "ERROR: regional_id is missing from $config_path" >&2
            return 1
        fi
        CLUSTER_PROJECT_ID="$REGIONAL_ID"
        export REGIONAL_ID
    else
        if ! MANAGEMENT_ID=$(jq -er '.management_id // empty' "$config_path"); then
            echo "ERROR: management_id is missing from $config_path" >&2
            return 1
        fi
        CLUSTER_PROJECT_ID="$MANAGEMENT_ID"
        export MANAGEMENT_ID
    fi

    if [ -z "$CLUSTER_PROJECT_ID" ]; then
        echo "ERROR: Cluster ID is missing from $config_path" >&2
        return 1
    fi

    REGION_DEPLOYMENT="$region_deployment"
    export AWS_REGION TARGET_ACCOUNT_ID CHILD_ADMIN_ROLE_NAME REGION_DEPLOYMENT
}

create_cluster_resource() {
    local cluster_type="$1"
    local config_path="$2"
    local region_deployment="$3"
    local service_role_arn buildspec_path timeout_minutes

    if [ "$cluster_type" = "regional" ]; then
        service_role_arn="${RC_CODEBUILD_ROLE_ARN:-}"
        buildspec_path="terraform/config/codebuild-regional-cluster/buildspec-combined.yml"
        timeout_minutes=90
    else
        service_role_arn="${MC_CODEBUILD_ROLE_ARN:-}"
        buildspec_path="terraform/config/codebuild-management-cluster/buildspec-combined.yml"
        timeout_minutes=180
    fi

    load_cluster_config "$cluster_type" "$config_path" "$region_deployment" || return 1
    if [ -z "$service_role_arn" ]; then
        echo "ERROR: Missing CodeBuild service role ARN for $cluster_type cluster $CLUSTER_PROJECT_ID" >&2
        return 1
    fi
    if ! PLATFORM_IMAGE=$(jq -er '.platform_image // empty' "$config_path"); then
        echo "ERROR: platform_image is missing from $config_path" >&2
        return 1
    fi
    bootstrap_target_state_bucket "$TARGET_ACCOUNT_ID" "$AWS_REGION" || return 1

    upsert_project "$cluster_type" "$CLUSTER_PROJECT_ID" "$service_role_arn" \
        "$buildspec_path" "$timeout_minutes" "$CLUSTER_PROJECT_ID" || return 1
}

delete_cluster_resource() {
    local cluster_type="$1"
    local config_path="$2"

    if [ ! -f "$config_path" ]; then
        echo "ERROR: Cluster config does not exist: $config_path" >&2
        return 1
    fi

    AWS_REGION=$(jq -er '.region // .target_region // "us-east-1"' "$config_path") || return 1
    export AWS_REGION

    if [ "$cluster_type" = "regional" ]; then
        CLUSTER_PROJECT_ID=$(jq -r '.regional_id // ""' "$config_path")
    else
        CLUSTER_PROJECT_ID=$(jq -r '.management_id // ""' "$config_path")
    fi

    if [ -z "$CLUSTER_PROJECT_ID" ]; then
        echo "ERROR: Cluster ID is missing from $config_path" >&2
        return 1
    fi

    delete_project "$CLUSTER_PROJECT_ID"
}

create_rc() {
    create_cluster_resource regional "$1" "$2"
}

delete_rc() {
    delete_cluster_resource regional "$1"
}

create_mc() {
    create_cluster_resource management "$1" "$2"
}

delete_mc() {
    delete_cluster_resource management "$1"
}

print_usage() {
    cat <<'EOF'
Usage:
  provision-cluster-resources.sh
  provision-cluster-resources.sh create-rc --config PATH --region-deployment REGION
  provision-cluster-resources.sh delete-rc --config PATH
  provision-cluster-resources.sh create-mc --config PATH --region-deployment REGION
  provision-cluster-resources.sh delete-mc --config PATH

The no-argument form processes all rendered RC/MC configs. Explicit actions
operate on one cluster and are suitable for the MC autoscaler. Explicit create
actions only create/update resources; the caller starts the pipeline at the
desired source revision.
EOF
}

run_cluster_action() {
    local action="$1"
    shift
    local config_path=""
    local region_deployment="${REGION_DEPLOYMENT:-}"

    while [ "$#" -gt 0 ]; do
        case "$1" in
            --config)
                [ "$#" -ge 2 ] || { echo "ERROR: --config requires a path" >&2; return 2; }
                config_path="$2"
                shift 2
                ;;
            --region-deployment)
                [ "$#" -ge 2 ] || { echo "ERROR: --region-deployment requires a value" >&2; return 2; }
                region_deployment="$2"
                shift 2
                ;;
            --environment)
                [ "$#" -ge 2 ] || { echo "ERROR: --environment requires a value" >&2; return 2; }
                ENVIRONMENT="$2"
                shift 2
                ;;
            --help|-h)
                print_usage
                return 0
                ;;
            *)
                echo "ERROR: Unknown option: $1" >&2
                return 2
                ;;
        esac
    done

    [ -n "$config_path" ] || { echo "ERROR: --config is required" >&2; return 2; }
    validate_environment || return 2

    case "$action" in
        create-rc|CreateRC)
            [ -n "$region_deployment" ] || { echo "ERROR: --region-deployment is required" >&2; return 2; }
            resolve_environment_hosted_zone "$region_deployment" || return 1
            create_rc "$config_path" "$region_deployment"
            ;;
        delete-rc|DeleteRC)
            delete_rc "$config_path"
            ;;
        create-mc|CreateMC)
            [ -n "$region_deployment" ] || { echo "ERROR: --region-deployment is required" >&2; return 2; }
            create_mc "$config_path" "$region_deployment"
            ;;
        delete-mc|DeleteMC)
            delete_mc "$config_path"
            ;;
        *)
            echo "ERROR: Unknown lifecycle action: $action" >&2
            print_usage >&2
            return 2
            ;;
    esac
}

ENVIRONMENT="${ENVIRONMENT:-${TARGET_ENVIRONMENT:-staging}}"

if [ "$#" -gt 0 ]; then
    case "$1" in
        create-rc|CreateRC|delete-rc|DeleteRC|create-mc|CreateMC|delete-mc|DeleteMC)
            run_cluster_action "$@"
            exit $?
            ;;
        --help|-h)
            print_usage
            exit 0
            ;;
        *)
            echo "ERROR: Unknown argument: $1" >&2
            print_usage >&2
            exit 2
            ;;
    esac
fi

# ──────────────────────────────────────────────────────────────────────────────
# Main Execution (preserves original flow)
# ──────────────────────────────────────────────────────────────────────────────

# Validate environment
validate_environment

# Detect TF state region
init_central_state
TF_STATE_REGION=""
if [ -d "deploy/${ENVIRONMENT}" ]; then
    FIRST_REGIONAL_JSON=$(find "deploy/${ENVIRONMENT}" -name "regional-cluster.json" -path "*/pipeline-provisioner-inputs/*" -type f | head -n 1)
    if [ -n "$FIRST_REGIONAL_JSON" ]; then
        TF_STATE_REGION=$(jq -r '.tf_state_region // empty' "$FIRST_REGIONAL_JSON" 2>/dev/null || echo "")
    fi
fi

if [ -z "$TF_STATE_REGION" ]; then
    BUCKET_REGION=$(aws s3api get-bucket-location --bucket "$TF_STATE_BUCKET" --region us-east-1 --query LocationConstraint --output text --no-cli-pager 2>/dev/null || echo "")
    if [ "$BUCKET_REGION" == "None" ] || [ "$BUCKET_REGION" == "null" ] || [ -z "$BUCKET_REGION" ]; then
        TF_STATE_REGION="us-east-1"
    else
        TF_STATE_REGION="$BUCKET_REGION"
    fi
fi

# FORCE_DELETE_ALL_PIPELINES CI hack
FORCE_DELETE_ALL_PIPELINES="${FORCE_DELETE_ALL_PIPELINES:-false}"
PROVISION_FAILURES=0

# ──────────────────────────────────────────────────────────────────────────────
# DNS Environment Zone (looked up; created/owned by rosa-seaplane-internal)
# ──────────────────────────────────────────────────────────────────────────────

for _first_region_dir in deploy/${ENVIRONMENT}/*/; do
    [ -d "$_first_region_dir" ] || continue
    _region_deployment=$(basename "$_first_region_dir")
    break
done

if [[ -n "${_region_deployment:-}" && "$FORCE_DELETE_ALL_PIPELINES" != "true" ]]; then
    resolve_environment_hosted_zone "$_region_deployment"
fi

# ──────────────────────────────────────────────────────────────────────────────
# Process regions
# ──────────────────────────────────────────────────────────────────────────────

if [ ! -d "deploy/${ENVIRONMENT}" ]; then
    echo "ERROR: Environment directory does not exist: deploy/${ENVIRONMENT}" >&2
    exit 1
fi

shopt -s nullglob
region_dirs=("deploy/${ENVIRONMENT}"/*/)
shopt -u nullglob

if [ ${#region_dirs[@]} -eq 0 ]; then
    echo "ERROR: No region directories found in deploy/${ENVIRONMENT}/" >&2
    exit 1
fi

for region_dir in deploy/${ENVIRONMENT}/*/; do
    [ -d "$region_dir" ] || continue

    REGION_DEPLOYMENT=$(basename "$region_dir")
    echo "Processing: $ENVIRONMENT / $REGION_DEPLOYMENT"

    # ── Regional Cluster ──────────────────────────────────────────────────────
    if [ -f "${region_dir}pipeline-provisioner-inputs/regional-cluster.json" ]; then
        REGIONAL_CONFIG="${region_dir}pipeline-provisioner-inputs/regional-cluster.json"

        DELETE_FLAG="$FORCE_DELETE_ALL_PIPELINES"

        if [ "$DELETE_FLAG" == "true" ]; then
            delete_rc "$REGIONAL_CONFIG"
        else
            if ! create_rc "$REGIONAL_CONFIG" "$REGION_DEPLOYMENT"; then
                echo "ERROR: Regional resource provisioning failed for $REGIONAL_CONFIG" >&2
                PROVISION_FAILURES=$((PROVISION_FAILURES + 1))
            fi
        fi
    fi

    # ── Management Clusters ───────────────────────────────────────────────────
    shopt -s nullglob
    _mc_configs=(${region_dir}pipeline-provisioner-inputs/management-cluster-*.json)
    shopt -u nullglob
    if [ ${#_mc_configs[@]} -gt 0 ]; then
        for mc_config in ${region_dir}pipeline-provisioner-inputs/management-cluster-*.json; do
            [ -e "$mc_config" ] || continue

            _mc_basename=$(basename "$mc_config" .json)
            CLUSTER_NAME="${_mc_basename#management-cluster-}"

            DELETE_FLAG="$FORCE_DELETE_ALL_PIPELINES"

            if [ "$DELETE_FLAG" == "true" ]; then
                delete_mc "$mc_config"
            else
                if ! create_mc "$mc_config" "$REGION_DEPLOYMENT"; then
                    echo "ERROR: Management resource provisioning failed for $mc_config" >&2
                    PROVISION_FAILURES=$((PROVISION_FAILURES + 1))
                fi
            fi
        done
    fi

done

if [ "$PROVISION_FAILURES" -gt 0 ]; then
    echo "ERROR: Cluster resource provisioning completed with $PROVISION_FAILURES failure(s)" >&2
    exit 1
fi

echo "✓ Cluster resource provisioning complete"
