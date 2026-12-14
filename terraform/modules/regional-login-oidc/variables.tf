variable "regional_id" {
  description = "Regional cluster identifier used to name the issuer resources."
  type        = string
}

variable "signer_role_arns" {
  description = "IAM role ARNs allowed to sign login tokens with the regional key. Everything else is denied."
  type        = list(string)

  validation {
    condition     = length(var.signer_role_arns) > 0
    error_message = "At least one signer role is required; a key nobody can sign with issues no logins."
  }
}

variable "force_destroy" {
  description = "Allow destroying the issuer bucket while it holds objects. Only for ephemeral environments, as with regional-oidc."
  type        = bool
  default     = false
}
