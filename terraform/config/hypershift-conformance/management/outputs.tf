# Names match terraform/config/management-cluster outputs where
# scripts/bootstrap-argocd.sh reads them.

output "management_id" {
  description = "MC name (hypershift-eks-<run_id>)."
  value       = local.management_id
}

output "cluster_name" {
  description = "EKS cluster name."
  value       = module.management_cluster.cluster_name
}

output "cluster_arn" {
  description = "EKS cluster ARN."
  value       = module.management_cluster.cluster_arn
}

output "cluster_endpoint" {
  description = "EKS API endpoint (public and private)."
  value       = module.management_cluster.cluster_endpoint
}

output "cluster_certificate_authority_data" {
  description = "EKS cluster CA (base64)."
  value       = module.management_cluster.cluster_certificate_authority_data
  sensitive   = true
}

output "vpc_id" {
  description = "MC VPC ID."
  value       = module.vpc.vpc_id
}

output "private_subnets" {
  description = "MC private subnet IDs."
  value       = module.vpc.private_subnet_ids
}

output "ecs_cluster_arn" {
  description = "ECS bootstrap cluster ARN."
  value       = module.ecs_bootstrap.ecs_cluster_arn
}

output "ecs_task_definition_arn" {
  description = "ECS bootstrap task definition ARN."
  value       = module.ecs_bootstrap.task_definition_arn
}

output "bootstrap_log_group_name" {
  description = "ECS bootstrap log group."
  value       = module.ecs_bootstrap.log_group_name
}

output "bootstrap_security_group_id" {
  description = "ECS bootstrap security group."
  value       = module.ecs_bootstrap.bootstrap_security_group_id
}

output "repository_url" {
  description = "Git repository ArgoCD syncs from."
  value       = module.ecs_bootstrap.repository_url
}

output "repository_branch" {
  description = "Git branch ArgoCD syncs from."
  value       = module.ecs_bootstrap.repository_branch
}

output "oidc_bucket_name" {
  description = "HyperShift OIDC bucket."
  value       = module.regional_oidc.bucket_name
}

output "oidc_cloudfront_domain" {
  description = "CloudFront domain serving the OIDC documents; HostedCluster issuer is https://<domain>/<infra-id>."
  value       = module.regional_oidc.cloudfront_domain_name
}

output "hypershift_operator_role_arn" {
  description = "HyperShift operator Pod Identity role."
  value       = module.hypershift_oidc.role_arn
}

output "hcp_dns_zone_name" {
  description = "Per-run HCP service zone (hypershift create cluster --external-dns-domain)."
  value       = aws_route53_zone.hcp.name
}

output "hcp_dns_zone_id" {
  description = "Per-run HCP service zone ID."
  value       = aws_route53_zone.hcp.zone_id
}
