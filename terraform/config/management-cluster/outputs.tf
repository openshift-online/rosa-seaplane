# =============================================================================
# Infrastructure Outputs for Bootstrap Configuration
# =============================================================================

# Cluster identification
output "cluster_name" {
  description = "EKS cluster name"
  value       = module.management_cluster.cluster_name
}

output "cluster_arn" {
  description = "EKS cluster ARN"
  value       = module.management_cluster.cluster_arn
}

output "cluster_endpoint" {
  description = "EKS cluster API server endpoint"
  value       = module.management_cluster.cluster_endpoint
}

output "cluster_certificate_authority_data" {
  description = "Base64 encoded certificate data for kubectl"
  value       = module.management_cluster.cluster_certificate_authority_data
  sensitive   = true
}

# Networking
output "vpc_id" {
  description = "VPC ID where cluster is deployed"
  value       = module.vpc.vpc_id
}

output "private_subnets" {
  description = "Private subnet IDs where worker nodes are deployed"
  value       = module.vpc.private_subnet_ids
}

output "cluster_security_group_id" {
  description = "EKS cluster security group ID"
  value       = module.vpc.cluster_security_group_id
}

# =============================================================================
# ECS Bootstrap Outputs for External Script Usage
# =============================================================================

output "ecs_cluster_arn" {
  description = "ECS cluster ARN for bootstrap tasks"
  value       = module.ecs_bootstrap.ecs_cluster_arn
}

output "ecs_cluster_name" {
  description = "ECS cluster name for bootstrap tasks"
  value       = module.ecs_bootstrap.ecs_cluster_name
}

output "ecs_task_definition_arn" {
  description = "ECS task definition ARN for bootstrap execution"
  value       = module.ecs_bootstrap.task_definition_arn
}

output "bootstrap_log_group_name" {
  description = "CloudWatch log group name for bootstrap operations"
  value       = module.ecs_bootstrap.log_group_name
}

output "bootstrap_security_group_id" {
  description = "Security group ID for bootstrap ECS tasks"
  value       = module.ecs_bootstrap.bootstrap_security_group_id
}

# =============================================================================
# ArgoCD Bootstrap Configuration Outputs
# =============================================================================

output "repository_url" {
  description = "Git repository URL for cluster configuration"
  value       = module.ecs_bootstrap.repository_url
}

output "repository_branch" {
  description = "Git branch for cluster configuration"
  value       = module.ecs_bootstrap.repository_branch
}

# =============================================================================
# Bastion Outputs (only available when enable_bastion = true)
# =============================================================================

output "bastion_ecs_cluster_name" {
  description = "ECS cluster name for bastion tasks"
  value       = var.enable_bastion ? module.bastion[0].ecs_cluster_name : null
}

output "bastion_log_group_name" {
  description = "CloudWatch log group name for bastion logs"
  value       = var.enable_bastion ? module.bastion[0].log_group_name : null
}

output "bastion_run_task_command" {
  description = "AWS CLI command to start a bastion task"
  value       = var.enable_bastion ? module.bastion[0].run_task_command : null
}

output "bastion_exec_command_template" {
  description = "AWS CLI command template to connect to a running bastion (replace <TASK_ID>)"
  value       = var.enable_bastion ? module.bastion[0].exec_command_template : null
}

output "bastion_ssm_port_forward_template" {
  description = "AWS CLI command template for SSM port forwarding (replace <TASK_ID> and <RUNTIME_ID>)"
  value       = var.enable_bastion ? module.bastion[0].ssm_port_forward_template : null
}

output "log_collector_task_family" {
  description = "Family name of the log-collector task definition"
  value       = var.enable_bastion ? module.bastion[0].log_collector_task_family : null
}

# =============================================================================
# HyperShift OIDC Outputs
# =============================================================================

output "hypershift_operator_role_arn" {
  description = "IAM role ARN for HyperShift operator"
  value       = module.hypershift_oidc.role_arn
}

output "oidc_bucket_name" {
  description = "S3 bucket name for regional OIDC discovery documents"
  value       = var.oidc_bucket_name
}

output "oidc_cloudfront_domain" {
  description = "CloudFront domain for regional OIDC issuer URL (prefix with https://)"
  value       = var.oidc_cloudfront_domain
}

# =============================================================================
# Prometheus Remote Write Outputs
# =============================================================================

output "rhobs_api_url" {
  description = "API Gateway URL for Prometheus remote_write"
  value       = var.rhobs_api_url
}

output "prometheus_role_arn" {
  description = "IAM role ARN for Prometheus sigv4-proxy"
  value       = one(module.prometheus_remote_write[*].prometheus_role_arn)
}

# =============================================================================
# CloudWatch Exporter Outputs
# =============================================================================

output "cloudwatch_exporter_role_arn" {
  description = "IAM role ARN for CloudWatch Exporter (Pod Identity)"
  value       = one(module.cloudwatch_exporter[*].role_arn)
}
# =============================================================================
# kube-applier Outputs
# =============================================================================

output "kube_applier_role_arn" {
  description = "IAM role ARN for the kube-applier-aws controller"
  value       = one(module.kube_applier[*].kube_applier_role_arn)
}

# =============================================================================
# ZOA Outputs
# =============================================================================

output "zoa_api_function_url" {
  description = "ZOA API Lambda Function URL (per-VPC endpoint for this MC)"
  value       = one(module.zoa_lambda[*].api_function_url)
}

output "zoa_boundary_ecs_cluster_arn" {
  description = "ECS cluster ARN for ZOA boundary tasks (MC target registration)"
  value       = one(module.zoa_lambda[*].boundary_ecs_cluster_arn)
}

output "zoa_boundary_task_definition_arn" {
  description = "Boundary task definition ARN (MC target registration)"
  value       = one(module.zoa_lambda[*].boundary_task_definition_arn)
}

output "zoa_boundary_security_group_id" {
  description = "Boundary ECS security group (MC target registration)"
  value       = one(module.zoa_lambda[*].boundary_security_group_id)
}
