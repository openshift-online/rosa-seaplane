# =============================================================================
# Outputs
# =============================================================================

# -----------------------------------------------------------------------------
# API Gateway
# -----------------------------------------------------------------------------

output "api_gateway_id" {
  description = "API Gateway REST API ID"
  value       = aws_api_gateway_rest_api.main.id
}

output "api_gateway_arn" {
  description = "API Gateway REST API ARN"
  value       = aws_api_gateway_rest_api.main.arn
}

output "invoke_url" {
  description = "API Gateway invoke URL (use this for testing)"
  value       = aws_api_gateway_stage.main.invoke_url
}

output "stage_name" {
  description = "API Gateway stage name"
  value       = aws_api_gateway_stage.main.stage_name
}

# -----------------------------------------------------------------------------
# VPC Link
# -----------------------------------------------------------------------------

output "vpc_link_id" {
  description = "VPC Link ID"
  value       = aws_apigatewayv2_vpc_link.main.id
}

output "vpc_link_arn" {
  description = "VPC Link ARN"
  value       = aws_apigatewayv2_vpc_link.main.arn
}

# -----------------------------------------------------------------------------
# ALB
# -----------------------------------------------------------------------------

output "alb_arn" {
  description = "Internal ALB ARN"
  value       = try(aws_lb.platform[0].arn, null)
}

output "alb_dns_name" {
  description = "Internal ALB DNS name"
  value       = try(aws_lb.platform[0].dns_name, null)
}

output "target_group_arn" {
  description = "Target group ARN for TargetGroupBinding"
  value       = var.enable_mtls ? aws_lb_target_group.platform_nlb[0].arn : aws_lb_target_group.platform[0].arn
}


# -----------------------------------------------------------------------------
# Security Groups
# -----------------------------------------------------------------------------

output "alb_security_group_id" {
  description = "ALB security group ID (add ingress rules for additional sources if needed)"
  value       = try(aws_security_group.alb[0].id, null)
}

output "vpc_link_security_group_id" {
  description = "VPC Link security group ID"
  value       = aws_security_group.vpc_link.id
}

# -----------------------------------------------------------------------------
# Helper Commands
# -----------------------------------------------------------------------------

output "test_command" {
  description = "awscurl command to test the API"
  value       = <<-EOT
    awscurl --service execute-api --region ${data.aws_region.current.id} \
      ${aws_api_gateway_stage.main.invoke_url}/api/v0/live
  EOT
}

# -----------------------------------------------------------------------------
# Custom Domain (only populated when api_domain_name is set)
# -----------------------------------------------------------------------------

output "api_domain_name" {
  description = "Custom domain name for the API (e.g. api.us-east-1.int0.rosa.devshift.net)"
  value       = var.api_domain_name != null ? aws_api_gateway_domain_name.api[0].domain_name : null
}

output "api_domain_regional_domain_name" {
  description = "API Gateway regional domain name — target for DNS alias/CNAME (e.g. d-abc123.execute-api.us-east-1.amazonaws.com)"
  value       = var.api_domain_name != null ? aws_api_gateway_domain_name.api[0].regional_domain_name : null
}

output "api_domain_regional_zone_id" {
  description = "API Gateway regional hosted zone ID for Route53 alias records"
  value       = var.api_domain_name != null ? aws_api_gateway_domain_name.api[0].regional_zone_id : null
}

output "acm_certificate_arn" {
  description = "ACM certificate ARN for the API custom domain"
  value       = var.api_domain_name != null ? aws_acm_certificate.api[0].arn : null
}


output "platform_api_mtls_enabled" {
  description = "Whether Platform API backend mTLS is enabled"
  value       = var.enable_mtls
}

output "platform_api_tls_server_name" {
  description = "Server certificate DNS name for the Platform API backend"
  value       = var.enable_mtls ? local.backend_server_name : ""
}

output "platform_api_tls_client_name" {
  description = "DNS name on the permitted Platform API gateway client certificate"
  value       = var.enable_mtls ? local.client_certificate_name : ""
}

output "platform_api_client_ca_pem_b64" {
  description = "Base64-encoded public PEM of the dedicated gateway client CA"
  value       = var.enable_mtls ? base64encode(local.client_ca_pem) : ""
}

output "platform_api_client_ca_sha256" {
  description = "SHA-256 of the exact PEM bytes installed by ArgoCD"
  value       = var.enable_mtls ? sha256(local.client_ca_pem) : ""
}

output "nlb_dns_name" {
  description = "Internal Platform API NLB DNS name"
  value       = try(aws_lb.platform_nlb[0].dns_name, null)
}

output "nlb_security_group_id" {
  description = "Internal Platform API NLB security group ID"
  value       = try(aws_security_group.nlb[0].id, null)
}

output "platform_api_gateway_client_certificate_arn" {
  description = "ACM client certificate on the Platform API REST stage"
  value       = try(aws_acm_certificate.gateway_client[0].arn, null)
}
