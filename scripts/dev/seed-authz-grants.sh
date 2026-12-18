#!/usr/bin/env bash
# Writes an account's first grants straight into the authz tables, in the API storage
# contract format: by default the account-admin role may manage authz and run every
# resource action except on deny-probe-tagged resources. CALLER_ARN can
# target another principal in the account. All tables live in the RC account, so
# rrp-rc writes every account's rows. Each record (a policy, or the two rows for an
# attachment) is written conditionally, matching what the management API deletes,
# so a rerun recreates any deleted record and skips existing ones.
# shortcut: pre-prod seeding until SSO org-admin linking replaces it.
#
# Usage: seed-authz-grants.sh <account-id> <table-prefix> [aws-profile]
# Optional: CALLER_ARN=<principal-arn>. Older callers can use ROLE_NAME or USER_NAME.
# The table prefix is the RC deployment_name: the region outside ephemeral.
# aws-profile defaults to rrp-rc (the RC identity that owns the authz tables).
set -euo pipefail

[[ $# -ge 2 && $# -le 3 && "$1" =~ ^[0-9]{12}$ && -n "$2" ]] || { echo "usage: $0 <12-digit-account-id> <table-prefix> [aws-profile]" >&2; exit 2; }
account=$1 prefix=$2 profile="${3:-rrp-rc}"

principal_data=$(python3 - "$account" "${CALLER_ARN:-}" "${ROLE_NAME:-}" "${USER_NAME:-}" <<'PY'
import hashlib
import json
import re
import sys

account, caller_arn, role_name, user_name = sys.argv[1:]
name_pattern = re.compile(r"^[A-Za-z0-9+=,.@_-]{1,64}$")

def fail(message):
    print(f"ERROR: {message}", file=sys.stderr)
    raise SystemExit(2)

if role_name and user_name:
    fail("set only one of ROLE_NAME or USER_NAME")

if caller_arn and (role_name or user_name):
    fail("set only CALLER_ARN when supplying an ARN")

default_arn = f"arn:aws:iam::{account}:role/rosa-seaplane-account-admin"
if caller_arn:
    match = re.fullmatch(rf"arn:aws:(iam|sts)::{account}:([^:]+)", caller_arn)
    if not match:
        fail("CALLER_ARN must identify a principal in ACCOUNT_ID")
    service, resource = match.groups()
    kind, *parts = resource.split("/")
    if not parts or any(not name_pattern.fullmatch(p) or p in (".", "..") for p in parts):
        fail("CALLER_ARN has an invalid principal name or path")
    iam = service == "iam" and kind in ("role", "user") and len(resource) <= 512
    session = service == "sts" and kind == "assumed-role" and len(parts) == 2
    if not (iam or session):
        fail("CALLER_ARN must be an IAM user, IAM role, or STS assumed-role ARN")
    principal_arn = caller_arn
    if kind == "role":
        role_name = parts[-1]
elif user_name:
    if not name_pattern.fullmatch(user_name) or user_name in (".", ".."):
        fail("USER_NAME must be a valid IAM user name (without a path)")
    principal_arn = f"arn:aws:iam::{account}:user/{user_name}"
else:
    role_name = role_name or "rosa-seaplane-account-admin"
    if not name_pattern.fullmatch(role_name) or role_name in (".", ".."):
        fail("ROLE_NAME must be a valid IAM role name (without a path)")
    principal_arn = f"arn:aws:iam::{account}:role/{role_name}"

if role_name:
    lookup_key = f"ACCOUNT#{account}#ROLE#aws/{account}/{role_name}"
else:
    lookup_key = f"ACCOUNT#{account}#EXACT#{principal_arn}"

if principal_arn != default_arn:
    suffix = hashlib.sha256(principal_arn.encode()).hexdigest()
    all_actions_id = f"e2e-all-actions-{suffix}"
    policy_admin_id = f"e2e-policy-admin-{suffix}"
else:
    all_actions_id = "e2e-all-actions"
    policy_admin_id = "e2e-policy-admin"

print(json.dumps({
    "principal_arn": principal_arn,
    "lookup_key": lookup_key,
    "all_actions_id": all_actions_id,
    "policy_admin_id": policy_admin_id,
}))
PY
)
principal_arn=$(jq -r '.principal_arn' <<<"${principal_data}")
principal_lookup_key=$(jq -r '.lookup_key' <<<"${principal_data}")
all_actions_id=$(jq -r '.all_actions_id' <<<"${principal_data}")
policy_admin_id=$(jq -r '.policy_admin_id' <<<"${principal_data}")

transactions=$(jq -nc \
  --arg a "${account}" \
  --arg pt "${prefix}-authz-policies" \
  --arg gt "${prefix}-authz-global" \
  --arg principal "${principal_arn}" \
  --arg principal_key "${principal_lookup_key}" \
  --arg all_actions_id "${all_actions_id}" \
  --arg policy_admin_id "${policy_admin_id}" '
  def put($t; $pk; $sk; $rev; $rec): {Put: {TableName: $t, ConditionExpression: "attribute_not_exists(pk)",
    Item: {pk: {S: $pk}, sk: {S: $sk}, revision: {S: $rev}, record: {S: ($rec | tojson)}}}};
  "ACCOUNT#\($a)" as $key
  | [[$all_actions_id, "permit(principal, action in Seaplane::Action::\"AllActions\", resource) unless { context.requestLabels.hasTag(\"authz-deny-probe\") };"],
     [$policy_admin_id, "permit(principal, action in Seaplane::Action::\"PolicyAdmin\", resource);"]]
  | to_entries[] | .key as $index | .value[0] as $id | .value[1] as $content
  | $ARGS.positional[2 * $index] as $policyRev | $ARGS.positional[2 * $index + 1] as $attachmentRev
  | {Policy: {ID: $id, Kind: "custom"}, PrincipalARN: $principal, Scope: "global",
      ID: $id, OwnerAccountID: $a, Region: "", Revision: $attachmentRev} as $attachment
  | {TransactItems: [put($pt; $key; "POLICY#\($id)"; $policyRev; {ID: $id, OwnerAccountID: $a, Content: $content, Revision: $policyRev, Kind: "custom"})]},
    {TransactItems: [put($gt; $key; "ATTACHMENT#\($id)"; $attachmentRev; $attachment),
                     put($gt; $principal_key; "ATTACHMENT#\($id)"; $attachmentRev; $attachment)]}
  ' --args $(python3 -c 'import uuid; [print(uuid.uuid4()) for _ in range(4)]'))

all_rows_exist='\[ConditionalCheckFailed(, ConditionalCheckFailed)*\]'
while IFS= read -r transaction; do
  record=$(jq -r '.TransactItems[0].Put.Item.sk.S' <<<"${transaction}")
  if output=$(AWS_PROFILE="${profile}" aws dynamodb transact-write-items --cli-input-json "${transaction}" 2>&1); then
    echo "Seeded authz record ${record} for ${account} (${principal_arn})"
    continue
  fi
  # Already seeded only if every row's condition failed; "None" for a row means it is missing.
  [[ "${output}" =~ ${all_rows_exist} ]] || { echo "ERROR: seeding authz grants for ${account}: ${output}" >&2; exit 1; }
  echo "Authz record ${record} for ${account} (${principal_arn}) already seeded"
done <<<"${transactions}"
