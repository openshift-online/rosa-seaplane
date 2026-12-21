# =============================================================================
# Data Sources
# =============================================================================

data "aws_caller_identity" "current" {}

data "aws_partition" "current" {}

# Current AWS region
data "aws_region" "current" {}

# Name+owners lookup when worker_node_ami_id is empty (validated in variables.tf). See config/defaults.yaml worker_node_ami @doc.
data "aws_ami" "worker_node" {
  count = var.worker_node_ami_id == "" && var.worker_node_ami_name != "" ? 1 : 0

  most_recent = true
  owners      = var.worker_node_ami_owners

  filter {
    name   = "name"
    values = [var.worker_node_ami_name]
  }

  filter {
    name   = "state"
    values = ["available"]
  }

  filter {
    name   = "architecture"
    values = ["x86_64"]
  }

  lifecycle {
    precondition {
      condition     = length(var.worker_node_ami_owners) > 0
      error_message = "worker_node_ami_owners must be set when worker_node_ami_name is used (worker_node_ami_id empty). See config/defaults.yaml worker_node_ami @doc."
    }
  }
}