#!/usr/bin/env bash
# Create or delete the per-run hypershift-conformance management cluster.
#
#   mc.sh up     terraform apply, ArgoCD bootstrap, wait for HyperShift, write
#                $SHARED_DIR/mgmt_kubeconfig
#   mc.sh down   delete leftover HostedClusters, terraform destroy, then delete
#                the EBS volumes of the MC's PersistentVolumes (idempotent)
#
# See lib.sh for inputs. Same entry point locally and in Prow.
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
hypershift_eks_require_tools aws terraform kubectl jq

HO_WAIT_SECONDS="${HYPERSHIFT_EKS_HO_WAIT_SECONDS:-2700}"
# EBS volume IDs of the MC's PersistentVolumes (Prometheus, HCP etcd, ...). The
# CSI driver creates them outside Terraform and they carry no cluster tag, so
# mc-down records the exact IDs before destroy; kept in the work dir so a re-run
# after a failed destroy still deletes them.
VOLUMES_FILE="${HYPERSHIFT_EKS_WORK_DIR}/ebs-volumes"

# Status line while waiting for HyperShift: ArgoCD apps and the two deployments.
mc_status() {
    local kc apps
    kc="$(hypershift_eks_mc_kubeconfig)"
    apps="$(kubectl --kubeconfig "$kc" -n argocd get applications -o json 2>/dev/null || echo '{"items":[]}')"
    jq -r '
        (.items | length) as $t
        | ([.items[] | select(.status.sync.status == "Synced")] | length) as $s
        | ([.items[] | select(.status.health.status == "Healthy")] | length) as $h
        | ([.items[] | select(.status.health.status != "Healthy") | .metadata.name] | join(",")) as $p
        | "argocd apps synced \($s)/\($t), healthy \($h)/\($t)" + (if $p != "" then " (not healthy: \($p))" else "" end)
    ' <<<"$apps"
    local d r
    for d in operator external-dns; do
        r="$(kubectl --kubeconfig "$kc" -n hypershift get deploy "$d" \
            -o jsonpath='{.status.readyReplicas}/{.spec.replicas}' 2>/dev/null || true)"
        printf ' | hypershift %s %s' "$d" "${r:-not created}"
    done
    echo
}

mc_hypershift_ready() {
    kubectl --kubeconfig "$(hypershift_eks_mc_kubeconfig)" -n hypershift wait \
        --for=condition=Available deploy/operator deploy/external-dns --timeout=5s
}

mc_up() {
    log "MC ${MC_ID} in ${REGION} (ArgoCD: ${REPOSITORY_URL}@${REPOSITORY_BRANCH})"

    hypershift_eks_phase "terraform state bucket"
    (cd "$HYPERSHIFT_EKS_ROOT" && AWS_PROFILE="$HYPERSHIFT_EKS_MC_PROFILE" AWS_REGION="$REGION" ./scripts/bootstrap-state.sh "$REGION" >/dev/null)
    hypershift_eks_phase_done

    hypershift_eks_phase "terraform apply"
    hypershift_eks_export_tf_vars
    hypershift_eks_tf_init
    hypershift_eks_tf apply -input=false -auto-approve
    hypershift_eks_phase_done

    hypershift_eks_phase "ArgoCD bootstrap (ECS task)"
    (cd "$HYPERSHIFT_EKS_ROOT" && \
        AWS_PROFILE="$HYPERSHIFT_EKS_MC_PROFILE" AWS_REGION="$REGION" \
        TERRAFORM_DIR="$HYPERSHIFT_EKS_TF_DIR" ENVIRONMENT="$HYPERSHIFT_EKS_ENV" REGION_DEPLOYMENT="$REGION" \
        IMAGE_REGISTRY_ACCOUNT_ID="" DNS_ZONE_OPERATOR_ROLE_ARN="" \
        ./scripts/bootstrap-argocd.sh management-cluster)
    hypershift_eks_phase_done

    hypershift_eks_phase "HyperShift operator and external-dns"
    hypershift_eks_iam_kubeconfig
    hypershift_eks_wait_progress "$HO_WAIT_SECONDS" "HyperShift" mc_hypershift_ready mc_status
    hypershift_eks_phase_done

    hypershift_eks_phase "token kubeconfig"
    "${HYPERSHIFT_EKS_DIR}/kubeconfig.sh"
    hypershift_eks_phase_done

    log "status: $(mc_status)"
    hypershift_eks_timing_summary "mc-up"
}

# HostedClusters left on the MC (normally removed by hc-delete). A failed
# delete does not stop the MC destroy (cleanup runs once in Prow and a leaked MC
# costs more), but mc-down exits non-zero at the end so the leak is visible.
SWEEP_FAILED=()
mc_sweep_hostedclusters() {
    local hcs hc
    hypershift_eks_iam_kubeconfig 2>/dev/null || { log "MC API not reachable; skipping HostedCluster sweep"; return 0; }
    hcs="$(hypershift_eks_kubectl get hostedclusters -A -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{"\n"}{end}' 2>/dev/null || true)"
    if [[ -z "$hcs" ]]; then
        log "no HostedClusters left on the MC"
        return 0
    fi
    for hc in $hcs; do
        log "leftover HostedCluster ${hc}: deleting"
        if HC_NAMESPACE="${hc%%/*}" HC_NAME="${hc##*/}" "${HYPERSHIFT_EKS_DIR}/hc.sh" delete; then
            log "leftover HostedCluster ${hc}: deleted"
        else
            log "leftover HostedCluster ${hc}: delete failed (continuing with MC destroy)"
            SWEEP_FAILED+=("$hc")
        fi
    done
}

# Record the EBS volume IDs behind the MC's PersistentVolumes (MC reachable only).
mc_record_volumes() {
    local vols n
    if ! vols="$(hypershift_eks_kubectl get pv -o json 2>/dev/null | jq -r \
        '.items[] | select(.spec.csi.driver == "ebs.csi.aws.com") | .spec.csi.volumeHandle')"; then
        log "MC API not reachable; cannot list PersistentVolumes (recorded: $(wc -l <"$VOLUMES_FILE" 2>/dev/null || echo 0))"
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
mc_delete_volumes() {
    local vol state failed=0
    if [[ ! -s "$VOLUMES_FILE" ]]; then
        log "no recorded EBS volumes"
        rm -f "$VOLUMES_FILE"
        return 0
    fi
    while read -r vol; do
        # Only an explicit not-found means removed; other errors keep the record.
        if ! state="$(hypershift_eks_aws ec2 describe-volumes --profile "$HYPERSHIFT_EKS_MC_PROFILE" \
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
        if [[ "$state" != "available" ]] && ! hypershift_eks_aws ec2 wait volume-available \
            --profile "$HYPERSHIFT_EKS_MC_PROFILE" --volume-ids "$vol" 2>/dev/null; then
            log "EBS volume ${vol}: still ${state}; not deleted"
            failed=1; continue
        fi
        if hypershift_eks_aws ec2 delete-volume --profile "$HYPERSHIFT_EKS_MC_PROFILE" --volume-id "$vol"; then
            log "EBS volume ${vol}: removed"
        else
            log "EBS volume ${vol}: delete failed"; failed=1
        fi
    done < "$VOLUMES_FILE"
    (( failed == 0 )) || die "some EBS volumes were not deleted; re-run mc-down (IDs in ${VOLUMES_FILE})"
    rm -f "$VOLUMES_FILE"
}

mc_down() {
    if ! hypershift_eks_state_exists; then
        log "no Terraform state for ${ID}; nothing to destroy"
        if [[ -s "$VOLUMES_FILE" ]]; then
            hypershift_eks_phase "EBS volumes"
            mc_delete_volumes
            hypershift_eks_phase_done
        fi
        return 0
    fi
    hypershift_eks_phase "HostedCluster sweep"
    hypershift_eks_export_tf_vars
    hypershift_eks_tf_init
    mc_sweep_hostedclusters
    mc_record_volumes
    hypershift_eks_phase_done

    hypershift_eks_phase "terraform destroy"
    hypershift_eks_tf destroy -input=false -auto-approve
    hypershift_eks_phase_done

    hypershift_eks_phase "EBS volumes"
    mc_delete_volumes
    hypershift_eks_phase_done

    rm -f "$HYPERSHIFT_EKS_MGMT_KUBECONFIG" "$HYPERSHIFT_EKS_IAM_KUBECONFIG"
    log "MC ${MC_ID} destroyed"
    hypershift_eks_timing_summary "mc-down"
    (( ${#SWEEP_FAILED[@]} == 0 )) || die "HostedCluster cleanup failed for: ${SWEEP_FAILED[*]}; guest resources may remain (re-run: make hypershift-eks-hc-delete ID=${ID} HC_NAME=<name>)"
}

case "${1:-}" in
    up) mc_up ;;
    down) mc_down ;;
    *) die "usage: $(basename "$0") up|down" ;;
esac
