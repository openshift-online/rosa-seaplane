#!/usr/bin/env bash
# The API suite creates clusters as the RC account. The CLI and lifecycle
# suites use the customer account. Both need the private candidate channel.
set -euo pipefail

# Only initialize accounts in a disposable region provisioned by this job.
# Standing environments and developer-provided endpoints manage their own grants.
outputs="${SHARED_DIR:-}/regional-terraform-outputs.json"
if [[ -z "${SHARED_DIR:-}" || ! -r "$outputs" || ! -r "$SHARED_DIR/eph-prefix" || -r "${CREDS_DIR:-/var/run/rosa-credentials}/api_url" ]]; then
  exit 0
fi
prefix=$(<"$SHARED_DIR/eph-prefix")
region="${AWS_DEFAULT_REGION:?}"
endpoint=$(jq -er '.api_gateway_invoke_url.value' "$outputs")
deployment=$(jq -er '.deployment_name.value' "$outputs")
if [[ "$prefix" != eph-?* || "$deployment" != "$region-$prefix" ||
      "$endpoint" != https://* || "$endpoint" != "${BASE_URL:?}" ]]; then
  exit 0
fi

rc_profile="${RC_AWS_PROFILE:-rrp-rc}"
grant_candidate() {
  local profile="$1" expected="$2" account current
  account=$(aws sts get-caller-identity --profile "$profile" --query Account --output text)
  if [[ ! "$account" =~ ^[0-9]{12}$ || "$account" != "$expected" ]]; then
    echo "ERROR: test account must match the signing profile $profile" >&2
    return 1
  fi
  current=$(AWS_PROFILE="$profile" awscurl --service execute-api --region "$region" --fail-with-body \
    "${endpoint}/api/v0/feature_gate")
  if ! jq -e --arg ns "account-$account" '.metadata.name == "features" and .metadata.namespace == $ns' >/dev/null <<<"$current"; then
    echo "ERROR: unexpected feature-gate identity for $profile" >&2
    return 1
  fi
  if jq -e '.spec.featureGates.PrivateUpgradeChannels == true' >/dev/null <<<"$current"; then
    return 0
  fi
  # The API synthesizes a read-only Default with no UID or resource version
  # when no object exists. Never replace an existing policy or explicit denial.
  if ! jq -e '.metadata.uid == null and .metadata.resourceVersion == null
               and .spec.featureSet == "Default" and (.spec.featureGates | length) == 0' >/dev/null <<<"$current"; then
    echo "ERROR: $profile needs PrivateUpgradeChannels, leaving its existing feature gates unchanged" >&2
    return 1
  fi
  AWS_PROFILE="$rc_profile" awscurl --service execute-api --region "$region" --fail-with-body \
    -X POST -H "Content-Type: application/json" \
    -d '{"metadata":{"name":"features"},"spec":{"featureSet":"Default","featureGates":{"PrivateUpgradeChannels":true}}}' \
    "${endpoint}/api/v0/account_feature_gates/${account}" >/dev/null
}

grant_candidate "$rc_profile" "${E2E_ACCOUNT_ID:?}"
if [[ -n "${E2E_CUSTOMER_ACCOUNT_ID:-}" ]]; then
  grant_candidate rrp-customer "$E2E_CUSTOMER_ACCOUNT_ID"
fi
