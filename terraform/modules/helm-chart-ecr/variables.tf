variable "cluster_id" {
  description = "Cluster identifier, used to namespace IAM resource names."
  type        = string
}

variable "eks_cluster_name" {
  description = "EKS cluster name for the Argo CD ECR Helm login Pod Identity association."
  type        = string
}

variable "environment" {
  description = "Environment name. Ephemeral repositories are force-deleted on teardown."
  type        = string
}

variable "tags" {
  description = "Common tags to apply to all resources."
  type        = map(string)
  default     = {}
}
