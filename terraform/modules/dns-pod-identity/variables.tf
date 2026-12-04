# =============================================================================
# DNS Pod Identity Module Variables
# =============================================================================

variable "tags" {
  description = "Base tags to merge with module-specific tags (function, module)"
  type        = map(string)
  default     = {}
}

variable "management_id" {
  description = "Management cluster identifier for resource naming"
  type        = string
}

variable "eks_cluster_name" {
  description = "EKS cluster name for Pod Identity associations"
  type        = string
}

variable "dns_zone_operator_role_arn" {
  description = "ARN of the RC-side dns-zone-operator role to assume for Route53 access. Empty when hosted_zone_ids (direct mode) is used."
  type        = string
  default     = ""
}

variable "hosted_zone_ids" {
  description = "Direct mode: Route53 hosted zone IDs in this account that external-dns and cert-manager may manage. Empty (default) keeps the assume-role mode. Do not combine with dns_zone_operator_role_arn."
  type        = list(string)
  default     = []

  validation {
    # Exactly one permission source; with neither, the DNS operator role would
    # get no Route53 access and external-dns/cert-manager would fail.
    condition     = (length(var.hosted_zone_ids) > 0) != (var.dns_zone_operator_role_arn != "")
    error_message = "Set exactly one of dns_zone_operator_role_arn (assume-role mode) or hosted_zone_ids (direct mode)."
  }
}
