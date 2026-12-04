#!/usr/bin/env bash
# Write a bearer-token kubeconfig for the MC to $SHARED_DIR/mgmt_kubeconfig.
#
# Uses the IAM kubeconfig once to create a cluster-admin ServiceAccount, then a
# TokenRequest token (default 12h) so CI steps without the AWS CLI can reach the MC.
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
hypershift_eks_require_tools aws kubectl jq terraform

TOKEN_DURATION="${HYPERSHIFT_EKS_TOKEN_DURATION:-12h}"

hypershift_eks_tf_init
OUTPUTS="$(hypershift_eks_tf output -json)"
ENDPOINT="$(jq -r '.cluster_endpoint.value' <<<"$OUTPUTS")"
CA_DATA="$(jq -r '.cluster_certificate_authority_data.value' <<<"$OUTPUTS")"
[[ -n "$ENDPOINT" && "$ENDPOINT" != "null" ]] || die "no cluster_endpoint output; is the MC up?"

hypershift_eks_iam_kubeconfig
hypershift_eks_kubectl create namespace hypershift-ci --dry-run=client -o yaml | hypershift_eks_kubectl apply -f - >/dev/null
hypershift_eks_kubectl -n hypershift-ci create serviceaccount ci-admin --dry-run=client -o yaml | hypershift_eks_kubectl apply -f - >/dev/null
hypershift_eks_kubectl create clusterrolebinding hypershift-ci-admin --clusterrole=cluster-admin \
    --serviceaccount=hypershift-ci:ci-admin --dry-run=client -o yaml | hypershift_eks_kubectl apply -f - >/dev/null

# Token handling: no tracing, nothing echoed.
{ set +x; } 2>/dev/null
TOKEN="$(hypershift_eks_kubectl -n hypershift-ci create token ci-admin --duration="$TOKEN_DURATION")"
umask 077
cat > "$HYPERSHIFT_EKS_MGMT_KUBECONFIG" <<KUBECONFIG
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
kubectl --kubeconfig "$HYPERSHIFT_EKS_MGMT_KUBECONFIG" get --raw /readyz >/dev/null || die "token kubeconfig does not work"
log "wrote ${HYPERSHIFT_EKS_MGMT_KUBECONFIG} (token valid ${TOKEN_DURATION})"
