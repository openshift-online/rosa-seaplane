#!/usr/bin/env bash
# Run the OCP conformance suite against the run's HostedCluster (local runs).
#
# Prow uses the release-repo hypershift-conformance chain instead; this mirrors its
# openshift-tests invocation so the same suite can be run by hand.
#
# Inputs (see lib.sh for the rest):
#   RELEASE_IMAGE   release to take openshift-tests from (default: the HostedCluster's)
#   TEST_SUITE      default openshift/conformance/parallel
#   TEST_SKIPS      basic regex of tests to skip, alternatives separated by \|
#                   (default: the hypershift-aws-conformance skips)
#   TEST_ARGS       extra openshift-tests arguments
# Results: $ARTIFACT_DIR/junit, $ARTIFACT_DIR/e2e.log
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
hypershift_eks_require_tools kubectl jq oc

TEST_SUITE="${TEST_SUITE:-openshift/conformance/parallel}"
DEFAULT_SKIPS='loadbalancer NLB should be reachable with target-node-labels\|loadbalancer NLB internal should be reachable with hairpinning traffic\|FIPS TestFIPS\|API LBs follow /readyz of kube-apiserver and stop sending requests before server shutdowns for external clients'
TEST_SKIPS="${TEST_SKIPS-$DEFAULT_SKIPS}"

[[ -s "$HYPERSHIFT_EKS_NESTED_KUBECONFIG" ]] || die "no guest kubeconfig; run hypershift-eks-hc-create first"
[[ -s "$HYPERSHIFT_EKS_MGMT_KUBECONFIG" ]] || die "no MC kubeconfig; run hypershift-eks-mc-up first"
PULL_SECRET="$(hypershift_eks_pull_secret)"

if [[ -z "${RELEASE_IMAGE:-}" ]]; then
    RELEASE_IMAGE="$(kubectl --kubeconfig "$HYPERSHIFT_EKS_MGMT_KUBECONFIG" -n "$HC_NAMESPACE" \
        get hostedcluster "$HC_NAME" -o jsonpath='{.spec.release.image}')"
fi
[[ -n "$RELEASE_IMAGE" ]] || die "cannot determine RELEASE_IMAGE"

# openshift-tests cached per tests image, so a HostedCluster recreated with
# another release under the same ID never runs the previous release's tests.
tests_img="$(oc adm release info --image-for=tests "$RELEASE_IMAGE" -a "$PULL_SECRET")"
[[ -n "$tests_img" ]] || die "cannot resolve the tests image of ${RELEASE_IMAGE}"
tests_dir="${HYPERSHIFT_EKS_BIN_DIR}/openshift-tests-$(sha256sum <<<"$tests_img" | cut -c1-16)"
TESTS_BIN="${tests_dir}/openshift-tests"
if [[ ! -x "$TESTS_BIN" ]]; then
    log "extracting openshift-tests from ${tests_img}"
    mkdir -p "$tests_dir"
    oc image extract "$tests_img" --path "/usr/bin/openshift-tests:${tests_dir}" \
        -a "$PULL_SECRET" --confirm >/dev/null
    chmod +x "$TESTS_BIN"
fi

export KUBECONFIG="$HYPERSHIFT_EKS_NESTED_KUBECONFIG"
export HYPERSHIFT_MANAGEMENT_CLUSTER_KUBECONFIG="$HYPERSHIFT_EKS_MGMT_KUBECONFIG"
export HYPERSHIFT_MANAGEMENT_CLUSTER_NAMESPACE="${HC_NAMESPACE}-${HC_NAME}"

region="$(oc get infrastructure cluster -o jsonpath='{.status.platformStatus.aws.region}')"
zone="$(oc get nodes -o jsonpath='{.items[0].metadata.labels.topology\.kubernetes\.io/zone}')"
TEST_PROVIDER="{\"type\":\"aws\",\"region\":\"${region}\",\"zone\":\"${zone}\",\"multizone\":true,\"multimaster\":true}"

mkdir -p "${ARTIFACT_DIR}/junit"
tests_file="${HYPERSHIFT_EKS_WORK_DIR}/tests.txt"
"$TESTS_BIN" run "$TEST_SUITE" --dry-run --provider "$TEST_PROVIDER" > "${tests_file}.all"
if [[ -n "$TEST_SKIPS" ]]; then
    # grep exits 1 when every test is skipped (valid, empty selection) and >1
    # on errors such as an invalid TEST_SKIPS regex.
    rc=0; grep -v -- "$TEST_SKIPS" "${tests_file}.all" > "$tests_file" || rc=$?
    (( rc <= 1 )) || die "TEST_SKIPS filter failed (grep exit ${rc}); check the regex: ${TEST_SKIPS}"
else
    cp "${tests_file}.all" "$tests_file"
fi
log "running ${TEST_SUITE}: $(wc -l < "$tests_file") of $(wc -l < "${tests_file}.all") tests"

# shellcheck disable=SC2086  # TEST_ARGS is a list of flags
"$TESTS_BIN" run "$TEST_SUITE" --provider "$TEST_PROVIDER" --file "$tests_file" \
    --junit-dir "${ARTIFACT_DIR}/junit" -o "${ARTIFACT_DIR}/e2e.log" ${TEST_ARGS:-}
