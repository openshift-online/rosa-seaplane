# =============================================================================
# hypershift-conformance management cluster — input variables
#
# Per-run values (run_id, images, repository) come from
# scripts/hypershift-conformance/mc.sh; static values come from the rendered
# deploy/hypershift-conformance/<region>/ inputs.
# =============================================================================

variable "region" {
  description = "AWS region for the MC."
  type        = string
}

variable "run_id" {
  description = "Per-run identifier. The MC is named hypershift-eks-<run_id>; all run resources are tagged with it."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9]{1,8}$", var.run_id))
    error_message = "run_id must be 1-8 lowercase letters or digits (keeps IAM role names within 64 characters)."
  }
}

variable "expiration" {
  description = "RFC 3339 timestamp after which the janitor may delete this run's resources (tag 'expiration')."
  type        = string
}

variable "environment" {
  description = "Environment label used for ArgoCD values paths (deploy/<environment>/<region>/)."
  type        = string
  default     = "hypershift-conformance"
}

variable "app_code" {
  description = "Tag: application code."
  type        = string
}

variable "service_phase" {
  description = "Tag: service phase."
  type        = string
}

variable "cost_center" {
  description = "Tag: cost center."
  type        = string
}

variable "container_image" {
  description = "Platform image for the ECS bootstrap task (rendered platform_image)."
  type        = string
}

variable "repository_url" {
  description = "Git repository ArgoCD syncs from."
  type        = string
}

variable "repository_branch" {
  description = "Git branch or revision ArgoCD syncs from."
  type        = string
  default     = "main"
}

variable "hypershift_operator_image" {
  description = "Optional HyperShift operator image override (PR builds). Empty keeps the hypershift chart value."
  type        = string
  default     = ""
}

variable "public_access_cidrs" {
  description = "CIDRs allowed to reach the public EKS API endpoint."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "worker_node_ami_id" {
  description = "Custom AMI for the Karpenter bootstrap node group (rendered worker_node_ami_id). Empty uses the EKS-optimized AMI."
  type        = string
  default     = ""
}

variable "worker_node_root_volume_size" {
  description = "Root volume size (GiB) for the Karpenter bootstrap node group."
  type        = number
  default     = 50
}

variable "hcp_slot_count" {
  description = "Number of HCP slots (one HostedCluster each)."
  type        = number
  default     = 1
}

variable "hcp_slot_cidrs" {
  description = "Secondary VPC CIDRs that hold the HCP slots (one /22 per slot)."
  type        = list(string)
  default     = ["10.1.0.0/16"]
}

variable "mc_ou_path" {
  description = "Exact AWS Organizations OU path of the MC account; scopes the OIDC writer/key-reader role trust."
  type        = string
}

variable "dns_parent_domain" {
  description = "Static parent for per-run HCP service zones (the hypershift chart external-dns filter), e.g. hypershift-eks.eph-ci0.rosa.devshift.org."
  type        = string
}

variable "environment_domain" {
  description = "Environment zone in the control account that delegates to the run zone, e.g. eph-ci0.rosa.devshift.org."
  type        = string
}

variable "control_aws_profile" {
  description = "AWS profile for the control (central) account, used only for the NS delegation record."
  type        = string
}
