# =============================================================================
# Local Values
# =============================================================================

locals {
  cluster_id = var.cluster_id

  # Explicit AMI ID wins; otherwise resolve regionally from name + owners at apply time.
  worker_node_ami_id_effective = (
    var.worker_node_ami_id != "" ? var.worker_node_ami_id :
    var.worker_node_ami_name != "" ? data.aws_ami.worker_node[0].id :
    ""
  )
  use_custom_worker_ami = local.worker_node_ami_id_effective != ""

  log_retention_days = 365

  common_tags = {
    function  = "cluster-infra"
    module    = "eks-cluster"
    ManagedBy = "terraform"
  }
}
