# =============================================================================
# Regional OIDC Module - Input Variables
# =============================================================================

variable "tags" {
  description = "Base tags to merge with module-specific tags (function, module)"
  type        = map(string)
  default     = {}
}

variable "regional_id" {
  description = "Regional cluster identifier, used for resource naming"
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9-]+$", var.regional_id))
    error_message = "regional_id must contain only lowercase letters, numbers, and hyphens."
  }
}

variable "mc_ou_path" {
  description = "AWS Organizations OU path for Management Cluster accounts (StringLike condition, supports wildcards)"
  type        = string
}

variable "force_destroy" {
  description = "Allow the OIDC S3 bucket to be destroyed even when it contains objects. Enable for ephemeral environments."
  type        = bool
  default     = false
}

variable "bucket_name" {
  description = "Override for the OIDC S3 bucket name. Empty (default) keeps hypershift-<regional_id>-oidc-<account_id>."
  type        = string
  default     = ""

  validation {
    condition     = var.bucket_name == "" || can(regex("^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$", var.bucket_name))
    error_message = "bucket_name must be a valid S3 bucket name (3-63 lowercase letters, numbers, dots, hyphens)."
  }
}
