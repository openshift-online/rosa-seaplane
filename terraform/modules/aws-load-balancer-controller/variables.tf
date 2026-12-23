variable "cluster_name" {
  description = "Name of the EKS cluster"
  type        = string
}

variable "target_group_arns" {
  description = "Target groups the controller may register targets in via TargetGroupBinding"
  type        = list(string)

  validation {
    condition     = length(var.target_group_arns) > 0
    error_message = "At least one TargetGroupBinding target group ARN must be provided."
  }
}

variable "namespace" {
  description = "Kubernetes namespace where the LBC is deployed"
  type        = string
  default     = "aws-load-balancer-controller"
}

variable "service_account" {
  description = "Kubernetes service account name for the LBC"
  type        = string
  default     = "aws-load-balancer-controller"
}

variable "tags" {
  description = "Additional tags to apply to resources"
  type        = map(string)
  default     = {}
}
