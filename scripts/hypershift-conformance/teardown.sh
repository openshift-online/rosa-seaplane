#!/usr/bin/env bash
# HyperShift conformance cleanup around the ephemeral teardown pipelines
# (called by scripts/dev/ephemeral-env.sh teardown for conformance environments):
#
#   teardown.sh pre    delete the HostedCluster(s) on the MC (guest infra, OIDC provider,
#                      base-domain zone; also by infra ID when no HostedCluster object is
#                      left) and record the EBS volumes of the MC's PersistentVolumes
#   teardown.sh post   delete the recorded EBS volumes once the MC is destroyed and
#                      remove the kubeconfigs (artifacts are kept)
#
# Idempotent; see lib.sh for inputs.
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
hcp_conformance_require_tools aws kubectl jq

# EBS volume IDs of the MC's PersistentVolumes (Prometheus, HCP etcd, ...). The
# CSI driver creates them outside Terraform and they carry no cluster tag, so
# the IDs are recorded before destroy; kept in the work dir so a re-run after a
# failed destroy still deletes them.
VOLUMES_FILE="${HCP_CONFORMANCE_WORK_DIR}/ebs-volumes"
# Cleanup that could not be completed (one line each). `post` reports it and fails,
# so the environment ends deprovisioning-failed; the aws-nuke janitor removes leftovers.
INCOMPLETE_FILE="${HCP_CONFORMANCE_WORK_DIR}/cleanup-incomplete"
note_incomplete() { echo "$*" >> "$INCOMPLETE_FILE"; log "cleanup incomplete: $*"; }

# HostedClusters left on the MC (normally removed by hc-delete). A failed
# delete does not stop the MC destroy (cleanup runs once in Prow and a leaked MC
# costs more), but teardown exits non-zero at the end so the leak is visible.
SWEEP_FAILED=()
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
        if HC_NAMESPACE="${hc%%/*}" HC_NAME="${hc##*/}" "${HCP_CONFORMANCE_DIR}/hc.sh" delete; then
            log "leftover HostedCluster ${hc}: deleted"
        else
            log "leftover HostedCluster ${hc}: delete failed (continuing with MC destroy)"
            SWEEP_FAILED+=("$hc")
        fi
    done
}

# Record the EBS volume IDs behind the MC's PersistentVolumes (MC reachable only).
record_volumes() {
    local vols n
    if ! vols="$(hcp_conformance_kubectl --request-timeout=30s get pv -o json 2>/dev/null | jq -r \
        '.items[] | select(.spec.csi.driver == "ebs.csi.aws.com") | .spec.csi.volumeHandle')"; then
        log "MC API not reachable; cannot list PersistentVolumes (recorded: $(wc -l <"$VOLUMES_FILE" 2>/dev/null || echo 0))"
        note_incomplete "PersistentVolume inventory failed: EBS volumes of ${MC_ID} not recorded (MC account, tag ebs.csi.aws.com/cluster=true)"
        return 0
    fi
    {
        if [[ -f "$VOLUMES_FILE" ]]; then cat "$VOLUMES_FILE"; fi
        echo "$vols"
    } | sed '/^$/d' | sort -u > "${VOLUMES_FILE}.tmp"
    mv "${VOLUMES_FILE}.tmp" "$VOLUMES_FILE"
    n="$(wc -l <"$VOLUMES_FILE")"
    log "recorded ${n} EBS volume(s) of PersistentVolumes for deletion after destroy"
}

# Delete the recorded volumes once detached (their nodes are gone after destroy).
delete_volumes() {
    local vol state failed=0
    if [[ ! -s "$VOLUMES_FILE" ]]; then
        log "no recorded EBS volumes"
        rm -f "$VOLUMES_FILE"
        return 0
    fi
    while read -r vol; do
        # Only an explicit not-found means removed; other errors keep the record.
        if ! state="$(hcp_conformance_aws ec2 describe-volumes --profile "$HCP_CONFORMANCE_MC_PROFILE" \
            --volume-ids "$vol" --query 'Volumes[0].State' --output text 2>&1)"; then
            if [[ "$state" == *"InvalidVolume.NotFound"* ]]; then
                log "EBS volume ${vol}: not found (already removed)"
            else
                log "EBS volume ${vol}: cannot inspect (${state##*$'\n'}); kept for retry"
                failed=1
            fi
            continue
        fi
        if [[ "$state" == "None" || "$state" == "deleted" ]]; then
            log "EBS volume ${vol}: not found (already removed)"
            continue
        fi
        if [[ "$state" == "deleting" ]]; then
            log "EBS volume ${vol}: being deleted (PVC removed with its HostedCluster)"
            continue
        fi
        if [[ "$state" != "available" ]] && ! hcp_conformance_aws ec2 wait volume-available \
            --profile "$HCP_CONFORMANCE_MC_PROFILE" --volume-ids "$vol" 2>/dev/null; then
            log "EBS volume ${vol}: still ${state}; not deleted"
            failed=1; continue
        fi
        if hcp_conformance_aws ec2 delete-volume --profile "$HCP_CONFORMANCE_MC_PROFILE" --volume-id "$vol"; then
            log "EBS volume ${vol}: removed"
        else
            log "EBS volume ${vol}: delete failed"; failed=1
        fi
    done < "$VOLUMES_FILE"
    (( failed == 0 )) || die "some EBS volumes were not deleted; re-run make ephemeral-teardown (IDs in ${VOLUMES_FILE})"
    rm -f "$VOLUMES_FILE"
}

# False only when EKS reports the MC as not found (e.g. provisioning failed before the
# MC existed): then no HostedCluster or PV can exist. Other errors count as "may exist",
# so failures are still reported.
mc_may_exist() {
    local err
    err="$(hcp_conformance_aws eks describe-cluster --profile "$HCP_CONFORMANCE_MC_PROFILE" --name "$MC_ID" 2>&1 >/dev/null)" \
        || [[ "$err" != *ResourceNotFoundException* ]]
}

teardown_pre() {
    if ! mc_may_exist; then
        # Keep entries from an earlier attempt: nothing here can re-check them.
        log "MC ${MC_ID} not found; no HostedCluster or PersistentVolumes to clean up"
        return 0
    fi
    # The MC is up, so everything below is re-checked and re-recorded.
    rm -f "$INCOMPLETE_FILE"
    hcp_conformance_phase "HostedCluster sweep"
    sweep_hostedclusters
    # Guest infra and zones by infra ID even without a HostedCluster object.
    if ! "${HCP_CONFORMANCE_DIR}/hc.sh" delete; then
        log "cleanup for ${HC_NAME} failed (continuing with the teardown)"
        SWEEP_FAILED+=("$HC_NAME")
    fi
    record_volumes
    hcp_conformance_phase_done
    rm -f "$HCP_CONFORMANCE_MGMT_KUBECONFIG" "$HCP_CONFORMANCE_IAM_KUBECONFIG"
    local hc
    for hc in "${SWEEP_FAILED[@]}"; do
        note_incomplete "HostedCluster cleanup failed: ${hc} (guest infra/IAM, IAM OIDC provider and base-domain zone in the customer account)"
    done
}

teardown_post() {
    hcp_conformance_phase "EBS volumes"
    ( delete_volumes ) || note_incomplete "EBS volume deletion incomplete (IDs in ${VOLUMES_FILE})"
    hcp_conformance_phase_done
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
