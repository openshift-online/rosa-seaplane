#!/usr/bin/env bash
# Container entry point for local runs of the openshift/release e2e steps.
set -euo pipefail

release_sha=$(git ls-remote --exit-code https://github.com/openshift/release.git refs/heads/main | cut -f1)
registry="https://raw.githubusercontent.com/openshift/release/${release_sha}/ci-operator/step-registry/rosa-seaplane"

SHARED_DIR=$(mktemp -d)
export SHARED_DIR E2E_REGION="${AWS_REGION:?}"
trap 'rm -rf "$SHARED_DIR"' EXIT

if [[ -n "${CLUSTER_PREFIX:-}" ]]; then
    declare -p REPOSITORY_URL PINNED_SHA > "$SHARED_DIR/rosa-seaplane-source.env"
else
    # Supply the same outputs Prow mounts as endpoint files. Keep full state
    # out of both the shared directory and the suite artifacts.
    state_outputs() {
        local profile="$1" key="$2" account
        account=$(aws sts get-caller-identity --profile "$profile" --query Account --output text)
        aws s3 cp --profile "$profile" "s3://terraform-state-${account}-${AWS_REGION}/${key}.tfstate" - |
            jq -e '.outputs | {api_gateway_invoke_url, rhobs_api_url, zoa_api_function_url, deployment_name}
                | if any(.[]?.value | strings; test("[\r\n\u0000]"))
                  then error("Multiline or NUL in e2e endpoint data") else . end'
    }
    state_outputs rrp-rc regional-cluster/regional > "$SHARED_DIR/regional-terraform-outputs.json"
    state_outputs rrp-mc management-cluster/mc01 > "$SHARED_DIR/management-terraform-outputs.json"
fi

# Standing jobs use the same command files with environment-specific step
# definitions. Apply each step's defaults in its own process, as Prow does.
run_step() (
    local step="$1" variant ref key assignment
    variant="$step"
    if [[ -z "${CLUSTER_PREFIX:-}" ]]; then
        case "$E2E_ENVIRONMENT" in
            integration) variant="${step}-int" ;;
            stage)       variant="${step}-stage" ;;
        esac
    fi
    ref="$SHARED_DIR/$variant.yaml"
    curl -fsSL --retry 3 "$registry/$variant/rosa-seaplane-$variant-ref.yaml" -o "$ref"
    curl -fsSL --retry 3 "$registry/$step/rosa-seaplane-$step-commands.sh" -o "$SHARED_DIR/$step.sh"
    yq -r '.ref.env[] | .name + "=" + .default' "$ref" > "$SHARED_DIR/$step.defaults"
    while IFS= read -r assignment; do
        key="${assignment%%=*}"
        [[ -v "$key" ]] || export "$key=${assignment#*=}"
    done < "$SHARED_DIR/$step.defaults"
    bash "$SHARED_DIR/$step.sh"
)

echo "Using openshift/release at $release_sha"
# Suite overrides belong to the run step. The env step scans exported lines
# for E2E_SRC_* when it writes the deployment pins.
(
    unset E2E_SUITE_ENV
    # e2e-env writes one KEY=value record per line.
    while IFS= read -r -d '' entry; do
        if [[ "$entry" == *$'\n'* || "$entry" == *$'\r'* ]]; then
            echo "Multiline input to e2e-env: ${entry%%=*}" >&2
            exit 1
        fi
    done < <(env -0)
    run_step e2e-env >/dev/null
)

# The run step sources this file. Quote the writer's literal values locally
# without mirroring its field list or printing the resolved endpoints.
while IFS= read -r assignment; do
    [[ -z "$assignment" || "$assignment" == '#'* ]] && continue
    key="${assignment%%=*}"
    [[ "$assignment" == *=* && "$key" =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]] || {
        echo "Invalid assignment in e2e.env" >&2
        exit 1
    }
    printf '%s=%q\n' "$key" "${assignment#*=}"
done < "$SHARED_DIR/e2e.env" > "$SHARED_DIR/quoted.env"
mv "$SHARED_DIR/quoted.env" "$SHARED_DIR/e2e.env"

# Preserve the developer branch/fork override. With neither option set the
# runner uses the API revision resolved from the deployment, exactly as in CI.
if [[ -n "${E2E_REF:-}${E2E_REPO:-}" ]]; then
    export E2E_SUITE_ENV="${E2E_SUITE_ENV:-}"$'\n'"E2E_SRC_api=${E2E_REPO:-https://github.com/openshift-online/rosa-seaplane-api.git}@${E2E_REF:-main}"
fi
run_step e2e-run
