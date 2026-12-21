# =============================================================================
# Required variables
# =============================================================================

variable "cluster_id" {
  description = "Unique identifier for the cluster, used as the base name for all resources."
  type        = string
}

# =============================================================================
# Kubernetes configuration
# =============================================================================

variable "cluster_version" {
  description = "EKS cluster version"
  type        = string
  default     = "1.37"

  validation {
    condition     = can(regex("^1\\.(2[89]|3[0-9])$", var.cluster_version))
    error_message = "Cluster version must be more modern."
  }
}

# =============================================================================
# VPC inputs (from vpc module)
# =============================================================================

variable "vpc_id" {
  description = "VPC ID where the EKS cluster will be deployed"
  type        = string
}

variable "private_subnet_ids" {
  description = "Private subnet IDs for EKS worker nodes"
  type        = list(string)
}

variable "control_plane_subnet_ids" {
  description = "Subnet IDs for the EKS control plane network interfaces. Empty uses private_subnet_ids."
  type        = list(string)
  default     = []
}

variable "cluster_security_group_id" {
  description = "Pre-created security group ID for EKS cluster control plane"
  type        = string
}

variable "vpc_endpoints_security_group_id" {
  description = "Pre-created security group ID for VPC endpoints"
  type        = string
}

# =============================================================================
# Karpenter configuration
# =============================================================================

variable "ami_kms_key_arn" {
  description = "ARN of the Red Hat KMS key used to encrypt RHEL FIPS AMI EBS snapshots. When set, an IAM policy granting kms:CreateGrant and kms:DescribeKey on this key is added to the Karpenter controller role. Leave empty to skip KMS policy creation."
  type        = string
  default     = ""
}

variable "worker_node_ami_id" {
  description = "Regional EC2 AMI ID (ami-…) for the Karpenter bootstrap managed node group. When set, worker_node_ami_name and worker_node_ami_owners are ignored. When empty, use worker_node_ami_name and worker_node_ami_owners together (data.aws_ami). When all unset, uses the EKS-optimized AL2023 AMI. See config/defaults.yaml worker_node_ami @doc."
  type        = string
  default     = ""
}

variable "worker_node_ami_name" {
  description = "EC2 AMI name for data.aws_ami when worker_node_ami_id is empty. Must be set together with worker_node_ami_owners (not optional). Ignored when worker_node_ami_id is set. See config/defaults.yaml worker_node_ami @doc."
  type        = string
  default     = ""
}

variable "worker_node_ami_owners" {
  description = "AMI owner account IDs for data.aws_ami when worker_node_ami_id is empty. Required whenever worker_node_ami_name is set. Ignored when worker_node_ami_id is set. See config/defaults.yaml worker_node_ami @doc."
  type        = list(string)
  default     = []

  validation {
    condition = (
      var.worker_node_ami_id != "" ||
      var.worker_node_ami_name == "" ||
      length(var.worker_node_ami_owners) > 0
    )
    error_message = "worker_node_ami_owners must be set when worker_node_ami_name is set and worker_node_ami_id is empty."
  }
}

variable "worker_node_root_volume_size" {
  description = "Root EBS volume size (GiB) for the Karpenter bootstrap nodes."
  type        = number
  default     = 50
}


# =============================================================================
# Hosted control plane (HCP) slots (management clusters only)
# =============================================================================

variable "hcp_slot_subnet_arns" {
  description = "Subnet ARNs of each HCP slot, keyed by slot number (vpc module output). Each slot gets its own node role and instance profile, scoped to its subnets. Empty (default) creates none."
  type        = map(list(string))
  default     = {}
}

# =============================================================================
# API endpoint access
# =============================================================================

variable "endpoint_public_access" {
  description = "Expose the EKS API endpoint publicly in addition to the private endpoint. Off by default (fully private clusters); only for CI profiles that need to reach the API from outside the VPC."
  type        = bool
  default     = false
}

variable "public_access_cidrs" {
  description = "CIDRs allowed to reach the public EKS API endpoint. Required (non-empty) when endpoint_public_access is true; ignored otherwise."
  type        = list(string)
  default     = []
}
