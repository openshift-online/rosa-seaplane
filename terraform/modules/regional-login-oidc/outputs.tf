output "issuer_url" {
  description = "HTTPS issuer URL advertised to hosted kube-apiservers."
  value       = local.issuer_url
}

output "signing_key_arn" {
  description = "ARN of the regional AWS IAM login signing key."
  value       = aws_kms_key.signing.arn
}

output "signing_key_id" {
  description = "KMS key ID published as the JWT key ID (kid)."
  value       = aws_kms_key.signing.key_id
}
