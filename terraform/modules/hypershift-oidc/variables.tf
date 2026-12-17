# =============================================================================
# HyperShift OIDC Module - Input Variables
# =============================================================================

variable "cluster_id" {
  description = "Management cluster identifier, used for resource prefixes"
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9-]+$", var.cluster_id))
    error_message = "cluster_id must contain only lowercase letters, numbers, and hyphens."
  }
}

variable "eks_cluster_name" {
  description = "EKS cluster name for Pod Identity association"
  type        = string
}

variable "oidc_bucket_name" {
  description = "S3 bucket name for OIDC discovery documents (owned by the Regional Cluster)"
  type        = string

  validation {
    condition     = length(trimspace(var.oidc_bucket_name)) > 0
    error_message = "oidc_bucket_name must be provided from RC Terraform state."
  }
}

# tflint-ignore: terraform_unused_declarations
variable "oidc_bucket_arn" {
  description = "S3 bucket ARN for OIDC discovery documents (owned by the Regional Cluster)"
  type        = string

  validation {
    condition     = length(trimspace(var.oidc_bucket_arn)) > 0
    error_message = "oidc_bucket_arn must be provided from RC Terraform state."
  }
}

variable "oidc_bucket_region" {
  description = "AWS region of the OIDC S3 bucket (owned by the Regional Cluster)"
  type        = string

  validation {
    condition     = length(trimspace(var.oidc_bucket_region)) > 0
    error_message = "oidc_bucket_region must be provided from RC Terraform state."
  }
}

variable "oidc_writer_role_arn" {
  description = "ARN of the RC-side oidc-writer IAM role (MC operator assumes this for OIDC S3+KMS access)"
  type        = string
  default     = ""
}

variable "oidc_key_reader_role_arn" {
  description = "ARN of the RC-side oidc-key-reader IAM role (MC ESO assumes this to read OIDC signing keys from Secrets Manager)"
  type        = string
  default     = ""
}

variable "oidc_cloudfront_domain" {
  description = "CloudFront domain name for the OIDC issuer URL (owned by the Regional Cluster)"
  type        = string

  validation {
    condition     = length(trimspace(var.oidc_cloudfront_domain)) > 0
    error_message = "oidc_cloudfront_domain must be provided from RC Terraform state."
  }
}

variable "tags" {
  description = "Additional tags to apply to all resources"
  type        = map(string)
  default     = {}
}

variable "secret_recovery_window_in_days" {
  description = "Days Secrets Manager keeps the config secret after destroy (0 = delete immediately, so the name can be reused; 7-30 otherwise)"
  type        = number
  default     = 30

  validation {
    condition     = var.secret_recovery_window_in_days == 0 || (var.secret_recovery_window_in_days >= 7 && var.secret_recovery_window_in_days <= 30)
    error_message = "secret_recovery_window_in_days must be 0 or between 7 and 30."
  }
}
