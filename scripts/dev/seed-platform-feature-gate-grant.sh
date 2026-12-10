#!/usr/bin/env bash
# Seeds the platform account's dedicated AccountFeatureGate management grant.
# This is intentionally separate from seed-authz-grants.sh: customer accounts
# must not receive cross-account feature-gate management.
#
# Usage: seed-platform-feature-gate-grant.sh <platform-account-id> <table-prefix> [aws-profile]
set -euo pipefail

[[ $# -ge 2 && $# -le 3 && "$1" =~ ^[0-9]{12}$ && -n "$2" ]] || {
    echo "usage: $0 <12-digit-platform-account-id> <table-prefix> [aws-profile]" >&2
    exit 2
}

account=$1 prefix=$2 profile="${3:-rrp-rc}"

# The grant is only valid for the platform account. Verify the target against
# the AWS account owning the credentials used for the DynamoDB write so a
# customer account cannot be granted cross-account feature-gate management by
# mistake.
caller_account=$(AWS_PROFILE="${profile}" aws sts get-caller-identity --query Account --output text)
[[ "${caller_account}" == "${account}" ]] || {
    echo "ERROR: account ${account} is not the platform account for profile ${profile} (caller account: ${caller_account})" >&2
    exit 1
}

policy_id="platform-account-feature-gate-admin"
policy_revision=$(python3 -c 'import uuid; print(uuid.uuid4())')
attachment_revision=$(python3 -c 'import uuid; print(uuid.uuid4())')
policy_table="${prefix}-authz-policies"
global_table="${prefix}-authz-global"
account_key="ACCOUNT#${account}"
role="rosa-seaplane-account-admin"
role_arn="arn:aws:iam::${account}:role/${role}"
content='permit(principal, action == Seaplane::Action::"ManageAccountFeatureGate", resource);'

policy_record=$(jq -nc \
    --arg table "${policy_table}" \
    --arg pk "${account_key}" \
    --arg sk "POLICY#${policy_id}" \
    --arg revision "${policy_revision}" \
    --arg id "${policy_id}" \
    --arg account "${account}" \
    --arg content "${content}" \
    '{TransactItems: [{Put: {TableName: $table, ConditionExpression: "attribute_not_exists(pk)", Item: {
        pk: {S: $pk}, sk: {S: $sk}, revision: {S: $revision},
        record: {S: ({ID: $id, OwnerAccountID: $account, Content: $content, Revision: $revision, Kind: "custom"} | tojson)}
    }}}]}')

attachment_record=$(jq -nc \
    --arg table "${global_table}" \
    --arg account_key "${account_key}" \
    --arg role_key "${account_key}#ROLE#aws/${account}/${role}" \
    --arg revision "${attachment_revision}" \
    --arg id "${policy_id}" \
    --arg account "${account}" \
    --arg principal "${role_arn}" \
    '{TransactItems: [
        {Put: {TableName: $table, ConditionExpression: "attribute_not_exists(pk)", Item: {
            pk: {S: $account_key}, sk: {S: ("ATTACHMENT#" + $id)}, revision: {S: $revision},
            record: {S: ({Policy: {ID: $id, Kind: "custom"}, PrincipalARN: $principal, Scope: "global", ID: $id, OwnerAccountID: $account, Region: "", Revision: $revision} | tojson)}
        }}},
        {Put: {TableName: $table, ConditionExpression: "attribute_not_exists(pk)", Item: {
            pk: {S: $role_key}, sk: {S: ("ATTACHMENT#" + $id)}, revision: {S: $revision},
            record: {S: ({Policy: {ID: $id, Kind: "custom"}, PrincipalARN: $principal, Scope: "global", ID: $id, OwnerAccountID: $account, Region: "", Revision: $revision} | tojson)}
        }}}
    ]}')

all_rows_exist='\[ConditionalCheckFailed(, ConditionalCheckFailed)*\]'
write_transaction() {
    local record=$1 transaction=$2
    if output=$(AWS_PROFILE="${profile}" aws dynamodb transact-write-items --cli-input-json "${transaction}" 2>&1); then
        echo "Seeded authz record ${record} for ${account}"
        return
    fi
    [[ "${output}" =~ ${all_rows_exist} ]] || {
        echo "ERROR: seeding platform feature-gate grant for ${account}: ${output}" >&2
        exit 1
    }
    echo "Authz record ${record} for ${account} already seeded"
}

write_transaction "POLICY#${policy_id}" "${policy_record}"
write_transaction "ATTACHMENT#${policy_id}" "${attachment_record}"
