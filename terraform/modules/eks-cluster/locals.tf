# =============================================================================
# Local Values
# =============================================================================

locals {
  cluster_id = var.cluster_id

  log_retention_days = 365

  eks_addon_versions = merge({
    ebs_csi           = "v1.69.0-eksbuild.1"
    pod_identity      = "v1.4.1-eksbuild.3"
    vpc_cni           = "v1.23.3-eksbuild.2"
    secrets_store_csi = "v3.2.0-eksbuild.1"
    coredns           = "v1.14.7-eksbuild.42"
    kube_proxy        = "v1.37.0-eksbuild.45"
    metrics_server    = "v0.8.1-eksbuild.10"
  }, var.eks_addon_versions)

  common_tags = {
    function  = "cluster-infra"
    module    = "eks-cluster"
    ManagedBy = "terraform"
  }
}
