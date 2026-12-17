#!/usr/bin/env bash
# HyperShift conformance cleanup around the ephemeral teardown pipelines
# (called by scripts/dev/ephemeral-env.sh teardown for CONFIG=MC_ONLY environments):
#
#   teardown.sh pre    delete the HostedCluster(s) on the MC (guest infra, OIDC provider,
#                      base-domain zone; also by infra ID when no HostedCluster object is
#                      left)
#   teardown.sh post   once the MC is destroyed: remove the kubeconfigs (artifacts are
#                      kept) and fail if `pre` left anything behind
#
# The MC's PersistentVolume EBS volumes are not handled here: like any ephemeral
# environment's, leftovers are removed by the aws-nuke janitor.
# Idempotent; see lib.sh for inputs.
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
hcp_conformance_require_tools aws kubectl jq

# Cleanup that could not be completed (one line each). `post` reports it and fails,
# so the environment ends deprovisioning-failed; the aws-nuke janitor removes leftovers.
INCOMPLETE_FILE="${HCP_CONFORMANCE_WORK_DIR}/cleanup-incomplete"
note_incomplete() { echo "$*" >> "$INCOMPLETE_FILE"; log "cleanup incomplete: $*"; }

# HostedClusters left on the MC (normally removed by hc-delete). A failed
# delete does not stop the MC destroy (cleanup runs once in Prow and a leaked MC
# costs more), but teardown exits non-zero at the end so the leak is visible.
SWEEP_FAILED=()
SWEPT=()
sweep_hostedclusters() {
    local hcs hc err
    if ! hcp_conformance_iam_kubeconfig 2>/dev/null; then
        note_incomplete "MC API not reachable: HostedCluster inventory of ${MC_ID} not checked"
        return 0
    fi
    err="$(mktemp)"
    if ! hcs="$(hcp_conformance_kubectl --request-timeout=30s get hostedclusters -A -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{"\n"}{end}' 2>"$err")"; then
        # No HostedCluster API (HyperShift never installed) means none can exist.
        if grep -q "the server doesn't have a resource type" "$err"; then
            hcs=""
        else
            note_incomplete "HostedCluster inventory of ${MC_ID} failed: $(tail -n1 "$err")"
            rm -f "$err"
            return 0
        fi
    fi
    rm -f "$err"
    if [[ -z "$hcs" ]]; then
        log "no HostedClusters left on the MC"
        return 0
    fi
    for hc in $hcs; do
        log "leftover HostedCluster ${hc}: deleting"
        SWEPT+=("$hc")
        if HC_NAMESPACE="${hc%%/*}" HC_NAME="${hc##*/}" "${HCP_CONFORMANCE_DIR}/hc.sh" delete; then
            log "leftover HostedCluster ${hc}: deleted"
        else
            log "leftover HostedCluster ${hc}: delete failed (continuing with MC destroy)"
            SWEEP_FAILED+=("$hc")
        fi
    done
}

# False only when EKS reports the MC as not found (e.g. provisioning failed before the
# MC existed): then no HostedCluster can exist. Other errors count as "may exist",
# so failures are still reported.
mc_may_exist() {
    local err
    err="$(hcp_conformance_aws eks describe-cluster --profile "$HCP_CONFORMANCE_MC_PROFILE" --name "$MC_ID" 2>&1 >/dev/null)" \
        || [[ "$err" != *ResourceNotFoundException* ]]
}

teardown_pre() {
    if ! mc_may_exist; then
        # Keep entries from an earlier attempt: nothing here can re-check them.
        log "MC ${MC_ID} not found; no HostedCluster to clean up"
        return 0
    fi
    # The MC is up, so everything below is re-checked.
    rm -f "$INCOMPLETE_FILE"
    log "sweeping HostedClusters on ${MC_ID}"
    sweep_hostedclusters
    # Guest infra and zones by infra ID even without a HostedCluster object (the
    # sweep already did this for a HostedCluster it deleted).
    if [[ " ${SWEPT[*]} " != *" ${HC_NAMESPACE}/${HC_NAME} "* ]] \
        && ! "${HCP_CONFORMANCE_DIR}/hc.sh" delete; then
        log "cleanup for ${HC_NAME} failed (continuing with the teardown)"
        SWEEP_FAILED+=("$HC_NAME")
    fi
    rm -f "$HCP_CONFORMANCE_MGMT_KUBECONFIG" "$HCP_CONFORMANCE_IAM_KUBECONFIG"
    local hc
    for hc in "${SWEEP_FAILED[@]}"; do
        note_incomplete "HostedCluster cleanup failed: ${hc} (guest infra/IAM, IAM OIDC provider and base-domain zone in the customer account)"
    done
}

teardown_post() {
    # The MC and HostedCluster are gone: drop every kubeconfig (artifacts are kept).
    rm -f "$HCP_CONFORMANCE_MGMT_KUBECONFIG" "$HCP_CONFORMANCE_IAM_KUBECONFIG" \
        "$HCP_CONFORMANCE_NESTED_KUBECONFIG" "${SHARED_DIR}/cluster-name"
    if [[ -s "$INCOMPLETE_FILE" ]]; then
        log "teardown left resources behind:"
        while read -r line; do log "  - ${line}"; done < "$INCOMPLETE_FILE"
        die "cleanup incomplete (listed above, also in ${INCOMPLETE_FILE}); the weekly aws-nuke janitor in each account removes leftovers"
    fi
}

case "${1:-}" in
    pre) teardown_pre ;;
    post) teardown_post ;;
    *) die "usage: $(basename "$0") pre|post" ;;
esac
