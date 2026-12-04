#!/usr/bin/env bash
# List hypershift-conformance MCs and their HostedClusters. Read-only: creates no
# AWS or cluster resources (no EKS access entries), unlike the per-run scripts.
#
# Usage: list.sh mc|hc
#   mc  EKS clusters named hypershift-eks-*, plus runs whose Terraform state still
#       has resources but no cluster (partial create or destroy)
#   hc  HostedClusters and NodePools on each MC (or only on ID when set)
#
# Inputs (environment): ID (optional, hc only), REGION (default us-east-1),
#   HYPERSHIFT_EKS_MC_PROFILE (default rrp-mc).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
REGION="${REGION:-us-east-1}"
PROFILE="${HYPERSHIFT_EKS_MC_PROFILE:-rrp-mc}"
PREFIX="hypershift-eks-"
STATE_PREFIX="hypershift-conformance/"

die() { echo "[hypershift-eks] ERROR: $*" >&2; exit 1; }
aws_mc() { aws --region "$REGION" --no-cli-pager --profile "$PROFILE" "$@"; }

for t in aws kubectl jq; do command -v "$t" >/dev/null 2>&1 || die "required tool not found: $t"; done
if [[ -n "${ID:-}" ]]; then
    [[ "$ID" =~ ^[a-z0-9]{1,8}$ ]] || die "ID must be 1-8 lowercase letters or digits, got '${ID}'"
fi

mc_names() {
    aws_mc eks list-clusters --query "clusters[?starts_with(@, \`${PREFIX}\`)]" --output text | tr '\t' '\n' | sed '/^$/d' | sort
}

list_mc() {
    local acct bucket names states c id n
    acct="$(aws_mc sts get-caller-identity --query Account --output text)"
    bucket="terraform-state-${acct}-${REGION}"
    names="$(mc_names)"
    # A missing bucket means no runs; any other listing error must not look
    # like "no orphaned state".
    local keys
    if ! keys="$(aws_mc s3api list-objects-v2 --bucket "$bucket" --prefix "$STATE_PREFIX" \
        --query 'Contents[].Key' --output text 2>&1)"; then
        [[ "$keys" == *NoSuchBucket* ]] || die "cannot list Terraform state in s3://${bucket}: ${keys##*$'\n'}"
        keys=""
    fi
    states="$(tr '\t' '\n' <<<"$keys" | sed -n "s|^${STATE_PREFIX}\(.*\)\.tfstate$|\1|p" | sort)"

    # Managed resources in a run's state; destroy leaves an empty state object behind.
    state_resources() {
        aws_mc s3 cp "s3://${bucket}/${STATE_PREFIX}${1}.tfstate" - 2>/dev/null \
            | jq '[.resources[]? | select(.mode == "managed")] | length' 2>/dev/null || echo "?"
    }

    {
        echo "ID NAME STATUS CREATED EXPIRATION TF_RESOURCES"
        for c in $names; do
            id="${c#"$PREFIX"}"
            aws_mc eks describe-cluster --name "$c" --output json | jq -r --arg id "$id" \
                --arg st "$(grep -qx "$id" <<<"$states" && state_resources "$id" || echo none)" \
                '.cluster | [$id, .name, .status, (.createdAt | sub("\\..*"; "") | sub("[+-][0-9:]+$"; "")),
                  (.tags.expiration // "-"), $st] | join(" ")'
        done
        # Non-empty state without a cluster: interrupted mc-up/mc-down; mc-down ID=<id> cleans up.
        # Empty state (successful mc-down) is not listed.
        for id in $states; do
            grep -qx "${PREFIX}${id}" <<<"$names" && continue
            n="$(state_resources "$id")"
            [[ "$n" == 0 ]] || echo "${id} ${PREFIX}${id} NO-CLUSTER - - ${n}"
        done
    } | column -t
}

# Kubeconfig for one MC without creating access entries: the run's token
# kubeconfig when it still works, else the caller's existing EKS access.
mc_kubeconfig() {
    local id="$1" out="$2" tok="${ROOT}/.hypershift-eks/${1}/mgmt_kubeconfig"
    if [[ -s "$tok" ]] && kubectl --kubeconfig "$tok" get --raw /readyz >/dev/null 2>&1; then
        cp "$tok" "$out"
    else
        aws_mc eks update-kubeconfig --name "${PREFIX}${id}" --kubeconfig "$out" >/dev/null
    fi
}

list_hc() {
    local names c id kc out
    if [[ -n "${ID:-}" ]]; then names="${PREFIX}${ID}"; else names="$(mc_names)"; fi
    [[ -n "$names" ]] || { echo "no ${PREFIX}* MCs in ${REGION}"; return 0; }
    kc="$(mktemp)"; trap 'rm -f "$kc"' RETURN
    for c in $names; do
        id="${c#"$PREFIX"}"
        echo "=== MC ${c}"
        if ! mc_kubeconfig "$id" "$kc" 2>/dev/null; then
            echo "  MC not found or not accessible"; continue
        fi
        if ! out="$(kubectl --kubeconfig "$kc" get hostedclusters -A -o json 2>&1)"; then
            echo "  MC API not reachable: ${out##*$'\n'}"; continue
        fi
        if [[ "$(jq '.items | length' <<<"$out")" == 0 ]]; then
            echo "  no HostedClusters"; continue
        fi
        jq -r '
            ["NAMESPACE","NAME","VERSION","AVAILABLE","PROGRESSING","DELETING"],
            (.items[] | [.metadata.namespace, .metadata.name,
                (.status.version.history[0].version // "-"),
                ((.status.conditions // [] | map(select(.type == "Available"))[0].status) // "-"),
                ((.status.conditions // [] | map(select(.type == "Progressing"))[0].status) // "-"),
                (if .metadata.deletionTimestamp then "yes" else "no" end)])
            | join(" ")' <<<"$out" | column -t | sed 's/^/  /'
        echo
        kubectl --kubeconfig "$kc" get nodepools -A 2>/dev/null | sed 's/^/  /' || true
    done
}

case "${1:-}" in
    mc) list_mc ;;
    hc) list_hc ;;
    *) die "usage: $0 mc|hc" ;;
esac
