#!/usr/bin/env bash
# Local runs only: write an AWS config with the profiles the hypershift-conformance
# scripts expect (rrp-central, rrp-rc, rrp-mc, rrp-customer) and print the export.
#
#   eval "$(scripts/hypershift-conformance/aws-config-local.sh)"
#
# Auth model matches scripts/dev/ephemeral-env.sh: SAML into the control account as
# the pool's control-admin role, then assume rosa-seaplane-account-admin in each
# child account. Prow mounts an aws_config with the same profile names instead.
#
# Inputs:
#   HYPERSHIFT_EKS_POOL           ci (default) or dev
#   HYPERSHIFT_EKS_ACCOUNTS_FILE  terragrunt account snapshot (default: sibling rosa-seaplane-internal checkout)
#   REGION             default us-east-1
#   HYPERSHIFT_EKS_AWS_CONFIG     output file (default .hypershift-eks/aws-<pool>.config)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
POOL="${HYPERSHIFT_EKS_POOL:-ci}"
REGION="${REGION:-us-east-1}"
case "$POOL" in ci|dev) ;; *) echo "HYPERSHIFT_EKS_POOL must be ci or dev" >&2; exit 1 ;; esac

ACCOUNTS_FILE="${HYPERSHIFT_EKS_ACCOUNTS_FILE:-${ROOT}/../rosa-seaplane-internal/infra/accounts/eph-${POOL}/terragrunt-accounts.json}"
[[ -f "$ACCOUNTS_FILE" ]] || { echo "accounts file not found: ${ACCOUNTS_FILE} (set HYPERSHIFT_EKS_ACCOUNTS_FILE)" >&2; exit 1; }
command -v jq >/dev/null || { echo "jq is required" >&2; exit 1; }

CENTRAL=$(jq -r '.control_account_id // empty' "$ACCOUNTS_FILE")
RC=$(jq -r --arg r "$REGION" '.[$r].rc_account_id // empty' "$ACCOUNTS_FILE")
MC=$(jq -r --arg r "$REGION" '.[$r].mc_account_ids.mc01 // empty' "$ACCOUNTS_FILE")
HCP=$(jq -r --arg r "$REGION" '.[$r].hcp_account_id // empty' "$ACCOUNTS_FILE")
for pair in "control:$CENTRAL" "rc:$RC" "mc01:$MC" "hcp:$HCP"; do
    [[ "${pair#*:}" =~ ^[0-9]{12}$ ]] || { echo "missing ${pair%%:*} account ID for ${REGION} in ${ACCOUNTS_FILE}" >&2; exit 1; }
done

OUT="${HYPERSHIFT_EKS_AWS_CONFIG:-${ROOT}/.hypershift-eks/aws-${POOL}.config}"
mkdir -p "$(dirname "$OUT")"
umask 077
cat > "$OUT" <<CONFIG
[profile rrp-central]
credential_process = uv run "${ROOT}/scripts/dev/cached_saml_credentials_process.py" ${CENTRAL} ${CENTRAL}-rosa-hyperfleet-eph-${POOL}-admin
region = ${REGION}
duration_seconds = 3600

[profile rrp-rc]
role_arn = arn:aws:iam::${RC}:role/rosa-seaplane-account-admin
source_profile = rrp-central
region = ${REGION}

[profile rrp-mc]
role_arn = arn:aws:iam::${MC}:role/rosa-seaplane-account-admin
source_profile = rrp-central
region = ${REGION}

[profile rrp-customer]
role_arn = arn:aws:iam::${HCP}:role/rosa-seaplane-account-admin
source_profile = rrp-central
region = ${REGION}
CONFIG

echo "AWS config for eph-${POOL} written to ${OUT}" >&2
printf 'export AWS_CONFIG_FILE=%q\n' "$OUT"
