#!/usr/bin/env bash
# The e2e suites create clusters as the customer account, which needs access to
# the private candidate channel.
set -euo pipefail

region="${AWS_DEFAULT_REGION:?}"
endpoint="${BASE_URL:?}"
rc_profile="${RC_AWS_PROFILE:-rrp-rc}"
customer_profile="${CUSTOMER_AWS_PROFILE:-rrp-customer}"

if ! aws configure export-credentials --profile "$customer_profile" --format process &>/dev/null; then
  echo "No $customer_profile profile — skipping private channel grant"
  exit 0
fi

grant_candidate() {
  local profile="$1" account current
  account=$(aws sts get-caller-identity --profile "$profile" --query Account --output text)
  if [[ ! "$account" =~ ^[0-9]{12}$ ]]; then
    echo "ERROR: could not resolve an account for profile $profile" >&2
    return 1
  fi
  current=$(AWS_PROFILE="$profile" awscurl --service execute-api --region "$region" --fail-with-body \
    "${endpoint}/api/v0/feature_gate")
  if ! jq -e --arg ns "account-$account" '.metadata.name == "features" and .metadata.namespace == $ns' >/dev/null <<<"$current"; then
    echo "ERROR: unexpected feature-gate identity for $profile" >&2
    return 1
  fi
  if jq -e '.spec.featureGates.PrivateUpgradeChannels == true' >/dev/null <<<"$current"; then
    echo "PrivateUpgradeChannels already granted to $account"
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
  echo "Granted PrivateUpgradeChannels to $account"
}

grant_candidate "$customer_profile"
