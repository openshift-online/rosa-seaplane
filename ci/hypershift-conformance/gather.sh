#!/usr/bin/env bash
# Collect diagnostics for the run (best effort; always exits 0).
#
#   MC:    oc adm inspect of the hypershift, HostedCluster and control-plane
#          namespaces; HostedCluster/NodePool YAML; ArgoCD application status
#   Guest: oc adm must-gather
# Output: $ARTIFACT_DIR/gather/
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
set +e
hcp_conformance_require_tools kubectl oc

DEST="${ARTIFACT_DIR}/gather"
# Bound every API request so an unhealthy API cannot stall the gather.
KUBECTL_TIMEOUT=(--request-timeout=30s)
mkdir -p "$DEST" || die "cannot create ${DEST}; no diagnostics collected"

# MC access: token kubeconfig if present, else IAM.
MC_KUBECONFIG="$HCP_CONFORMANCE_MGMT_KUBECONFIG"
if ! kubectl "${KUBECTL_TIMEOUT[@]}" --kubeconfig "$MC_KUBECONFIG" get --raw /readyz >/dev/null 2>&1; then
    hcp_conformance_iam_kubeconfig >/dev/null 2>&1 && MC_KUBECONFIG="$HCP_CONFORMANCE_IAM_KUBECONFIG"
fi

if kubectl "${KUBECTL_TIMEOUT[@]}" --kubeconfig "$MC_KUBECONFIG" get --raw /readyz >/dev/null 2>&1; then
    log "gathering MC state"
    timeout 600 oc --kubeconfig "$MC_KUBECONFIG" adm inspect \
        ns/hypershift "ns/${HC_NAMESPACE}" "ns/${HC_NAMESPACE}-${HC_NAME}" \
        --dest-dir "${DEST}/mc-inspect" >"${DEST}/mc-inspect.log" 2>&1
    kubectl "${KUBECTL_TIMEOUT[@]}" --kubeconfig "$MC_KUBECONFIG" -n "$HC_NAMESPACE" get hostedcluster,nodepool -o yaml \
        > "${DEST}/hostedcluster-nodepool.yaml" 2>&1
    kubectl "${KUBECTL_TIMEOUT[@]}" --kubeconfig "$MC_KUBECONFIG" -n argocd get applications \
        -o custom-columns=NAME:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status \
        > "${DEST}/argocd-applications.txt" 2>&1
    kubectl "${KUBECTL_TIMEOUT[@]}" --kubeconfig "$MC_KUBECONFIG" get nodes -o wide > "${DEST}/mc-nodes.txt" 2>&1
else
    log "MC not reachable; skipping MC gather"
fi

if [[ -s "$HCP_CONFORMANCE_NESTED_KUBECONFIG" ]] && \
    kubectl "${KUBECTL_TIMEOUT[@]}" --kubeconfig "$HCP_CONFORMANCE_NESTED_KUBECONFIG" get --raw /readyz >/dev/null 2>&1; then
    log "gathering guest must-gather"
    timeout 1800 oc --kubeconfig "$HCP_CONFORMANCE_NESTED_KUBECONFIG" adm must-gather \
        --dest-dir "${DEST}/guest-must-gather" >"${DEST}/guest-must-gather.log" 2>&1
else
    log "guest not reachable; skipping must-gather"
fi

log "gather written to ${DEST}"
exit 0
