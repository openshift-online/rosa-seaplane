#!/usr/bin/env bash
# Write a bearer-token kubeconfig for the MC to $SHARED_DIR/mgmt_kubeconfig.
#
# Uses the IAM kubeconfig once to create a cluster-admin ServiceAccount, then a
# TokenRequest token (default 12h) so CI steps without the AWS CLI can reach the MC.
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
hcp_conformance_require_tools aws kubectl jq

TOKEN_DURATION="${HCP_CONFORMANCE_TOKEN_DURATION:-12h}"

OUTPUTS="$(hcp_conformance_mc_outputs)"
ENDPOINT="$(jq -r '.cluster_endpoint.value' <<<"$OUTPUTS")"
CA_DATA="$(jq -r '.cluster_certificate_authority_data.value' <<<"$OUTPUTS")"
[[ -n "$ENDPOINT" && "$ENDPOINT" != "null" ]] || die "no cluster_endpoint output; is the MC up?"

hcp_conformance_iam_kubeconfig
hcp_conformance_kubectl create namespace hypershift-ci --dry-run=client -o yaml | hcp_conformance_kubectl apply -f - >/dev/null
hcp_conformance_kubectl -n hypershift-ci create serviceaccount ci-admin --dry-run=client -o yaml | hcp_conformance_kubectl apply -f - >/dev/null
hcp_conformance_kubectl create clusterrolebinding hypershift-ci-admin --clusterrole=cluster-admin \
    --serviceaccount=hypershift-ci:ci-admin --dry-run=client -o yaml | hcp_conformance_kubectl apply -f - >/dev/null

# Token handling: no tracing, nothing echoed.
{ set +x; } 2>/dev/null
TOKEN="$(hcp_conformance_kubectl -n hypershift-ci create token ci-admin --duration="$TOKEN_DURATION")"
umask 077
cat > "$HCP_CONFORMANCE_MGMT_KUBECONFIG" <<KUBECONFIG
apiVersion: v1
kind: Config
clusters:
- name: ${MC_ID}
  cluster:
    server: ${ENDPOINT}
    certificate-authority-data: ${CA_DATA}
contexts:
- name: ${MC_ID}
  context:
    cluster: ${MC_ID}
    user: ci-admin
current-context: ${MC_ID}
users:
- name: ci-admin
  user:
    token: ${TOKEN}
KUBECONFIG
unset TOKEN
kubectl --kubeconfig "$HCP_CONFORMANCE_MGMT_KUBECONFIG" get --raw /readyz >/dev/null || die "token kubeconfig does not work"
log "wrote ${HCP_CONFORMANCE_MGMT_KUBECONFIG} (token valid ${TOKEN_DURATION})"
