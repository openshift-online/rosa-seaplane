# =============================================================================
# Infrastructure Outputs for Bootstrap Configuration
# =============================================================================

# Cluster identification
output "cluster_name" {
  description = "EKS cluster name"
  value       = one(module.regional_cluster[*].cluster_name)
}

output "cluster_arn" {
  description = "EKS cluster ARN"
  value       = one(module.regional_cluster[*].cluster_arn)
}

output "cluster_endpoint" {
  description = "EKS cluster API server endpoint"
  value       = one(module.regional_cluster[*].cluster_endpoint)
}

output "cluster_certificate_authority_data" {
  description = "Base64 encoded certificate data for kubectl"
  value       = one(module.regional_cluster[*].cluster_certificate_authority_data)
  sensitive   = true
}

# Networking
output "vpc_id" {
  description = "VPC ID where cluster is deployed"
  value       = one(module.vpc[*].vpc_id)
}

output "private_subnets" {
  description = "Private subnet IDs where worker nodes are deployed"
  value       = one(module.vpc[*].private_subnet_ids)
}

output "vpc_cidr" {
  description = "VPC CIDR block"
  value       = one(module.vpc[*].vpc_cidr)
}

output "cluster_security_group_id" {
  description = "EKS cluster security group ID"
  value       = one(module.vpc[*].cluster_security_group_id)
}

output "seaplane_db_security_group_id" {
  description = "Seaplane DB RDS security group ID"
  value       = one(module.seaplane_db[*].security_group_id)
}

output "node_security_group_id" {
  description = "EKS node/pod security group ID (Auto Mode primary SG)"
  value       = one(module.regional_cluster[*].node_security_group_id)
}

# =============================================================================
# ECS Bootstrap Outputs for External Script Usage
# =============================================================================

output "ecs_cluster_arn" {
  description = "ECS cluster ARN for bootstrap tasks"
  value       = one(module.ecs_bootstrap[*].ecs_cluster_arn)
}

output "ecs_cluster_name" {
  description = "ECS cluster name for bootstrap tasks"
  value       = one(module.ecs_bootstrap[*].ecs_cluster_name)
}

output "ecs_task_definition_arn" {
  description = "ECS task definition ARN for bootstrap execution"
  value       = one(module.ecs_bootstrap[*].task_definition_arn)
}

output "bootstrap_log_group_name" {
  description = "CloudWatch log group name for bootstrap operations"
  value       = one(module.ecs_bootstrap[*].log_group_name)
}

output "bootstrap_security_group_id" {
  description = "Security group ID for bootstrap ECS tasks"
  value       = one(module.ecs_bootstrap[*].bootstrap_security_group_id)
}

# =============================================================================
# ArgoCD Bootstrap Configuration Outputs
# =============================================================================

output "repository_url" {
  description = "Git repository URL for cluster configuration"
  value       = one(module.ecs_bootstrap[*].repository_url)
}

output "repository_branch" {
  description = "Git branch for cluster configuration"
  value       = one(module.ecs_bootstrap[*].repository_branch)
}

# =============================================================================
# Bastion Outputs (only available when enable_bastion = true)
# =============================================================================

output "bastion_ecs_cluster_name" {
  description = "ECS cluster name for bastion tasks"
  value       = one(module.bastion[*].ecs_cluster_name)
}

output "bastion_log_group_name" {
  description = "CloudWatch log group name for bastion logs"
  value       = one(module.bastion[*].log_group_name)
}

output "bastion_run_task_command" {
  description = "AWS CLI command to start a bastion task"
  value       = one(module.bastion[*].run_task_command)
}

output "bastion_exec_command_template" {
  description = "AWS CLI command template to connect to a running bastion (replace <TASK_ID>)"
  value       = one(module.bastion[*].exec_command_template)
}

output "bastion_ssm_port_forward_template" {
  description = "AWS CLI command template for SSM port forwarding (replace <TASK_ID> and <RUNTIME_ID>)"
  value       = one(module.bastion[*].ssm_port_forward_template)
}

output "log_collector_task_family" {
  description = "Family name of the log-collector task definition"
  value       = one(module.bastion[*].log_collector_task_family)
}

# =============================================================================
# API Gateway Outputs
# =============================================================================

output "api_gateway_invoke_url" {
  description = "API Gateway invoke URL for testing"
  value       = one(module.api_gateway[*].invoke_url)
}

output "api_gateway_id" {
  description = "API Gateway REST API ID"
  value       = one(module.api_gateway[*].api_gateway_id)
}

output "api_target_group_arn" {
  description = "Target group ARN for TargetGroupBinding in Kubernetes"
  value       = one(module.api_gateway[*].target_group_arn)
}

output "thanos_target_group_arn" {
  description = "Target group ARN for Thanos Receive TargetGroupBinding (dedicated RHOBS ALB)"
  value       = one(module.rhobs_api_gateway[*].thanos_receive_target_group_arn)
}

output "thanos_query_target_group_arn" {
  description = "Target group ARN for Thanos Query Frontend TargetGroupBinding (dedicated RHOBS ALB)"
  value       = one(module.rhobs_api_gateway[*].thanos_query_target_group_arn)
}

output "rhobs_api_url" {
  description = "RHOBS API Gateway invoke URL (used for both MC remote_write and Thanos Query)"
  value       = one(module.rhobs_api_gateway[*].invoke_url)
}

output "api_alb_dns_name" {
  description = "Internal ALB DNS name"
  value       = one(module.api_gateway[*].alb_dns_name)
}

output "api_alb_security_group_id" {
  description = "ALB security group ID"
  value       = one(module.api_gateway[*].alb_security_group_id)
}

output "api_test_command" {
  description = "awscurl command to test the API"
  value       = one(module.api_gateway[*].test_command)
}

# =============================================================================
# DNS Outputs
# =============================================================================

output "regional_hosted_zone_id" {
  description = "Route53 hosted zone ID for the regional domain (e.g. us-east-1.int0.rosa.devshift.org)"
  value       = var.environment_domain != null ? aws_route53_zone.regional[0].zone_id : null
}

output "regional_domain" {
  description = "Regional domain name (e.g. us-east-1.int0.rosa.devshift.org)"
  value       = var.environment_domain != null ? "${var.region}.${var.environment_domain}" : null
}

output "regional_name_servers" {
  description = "NS records for the regional zone"
  value       = var.environment_domain != null ? aws_route53_zone.regional[0].name_servers : null
}


output "dns_zone_operator_role_arn" {
  description = "ARN of the dns-zone-operator role the MC operators (external-dns, cert-manager) assume for Route53 access. Created in the DNS shard account when configured, else the RC account. Consumed by the MC buildspec (same pattern as the zoa_* role ARNs)."
  value       = var.environment_domain != null ? module.dns_zone_operator[0].role_arn : null
}

output "api_domain_name" {
  description = "Custom domain name for the API (e.g. api.us-east-1.int0.rosa.devshift.org)"
  value       = one(module.api_gateway[*].api_domain_name)
}

output "api_domain_regional_domain_name" {
  description = "API Gateway regional domain name — target for DNS alias/CNAME"
  value       = one(module.api_gateway[*].api_domain_regional_domain_name)
}

# =============================================================================
# Seaplane Operator Outputs
# =============================================================================

output "seaplane_operator_role_arn" {
  description = "IAM role ARN for seaplane-operator (Pod Identity)"
  value       = one(aws_iam_role.seaplane_operator[*].arn)
}

output "seaplane_db_endpoint" {
  description = "Seaplane DB RDS endpoint (host:port)"
  value       = one(module.seaplane_db[*].endpoint)
}

output "seaplane_db_dsn_secret_arn" {
  description = "ARN of the Secrets Manager secret containing the PostgreSQL DSN"
  value       = one(module.seaplane_db[*].dsn_secret_arn)
}

output "seaplane_db_dsn_secret_name" {
  description = "Name of the Secrets Manager secret containing the PostgreSQL DSN"
  value       = one(module.seaplane_db[*].dsn_secret_name)
}

# ElastiCache Valkey
output "seaplane_redis_endpoint" {
  description = "ElastiCache Valkey endpoint for rate limiting (null if disabled)"
  value       = one(module.elasticache_valkey[*].endpoint)
}

output "seaplane_redis_port" {
  description = "ElastiCache Valkey port (null if disabled)"
  value       = one(module.elasticache_valkey[*].port)
}

# =============================================================================
# CloudWatch Exporter Outputs
# =============================================================================

output "cloudwatch_exporter_role_arn" {
  description = "IAM role ARN for CloudWatch Exporter (Pod Identity)"
  value       = one(module.cloudwatch_exporter[*].role_arn)
}

# =============================================================================
# Regional OIDC Outputs
# =============================================================================

output "oidc_cloudfront_domain" {
  description = "CloudFront domain for the regional OIDC issuer URL (prefix with https://)"
  value       = module.regional_oidc.cloudfront_domain_name
}

output "oidc_bucket_name" {
  description = "S3 bucket name for regional OIDC discovery documents"
  value       = module.regional_oidc.bucket_name
}

output "oidc_bucket_arn" {
  description = "S3 bucket ARN for regional OIDC discovery documents"
  value       = module.regional_oidc.bucket_arn
}

output "oidc_bucket_region" {
  description = "AWS region of the regional OIDC S3 bucket"
  value       = module.regional_oidc.bucket_region
}

output "oidc_writer_role_arn" {
  description = "ARN of the RC-side oidc-writer IAM role (MC operators assume this for OIDC S3+KMS access)"
  value       = module.regional_oidc.oidc_writer_role_arn
}

# =============================================================================
# Thanos Infrastructure Outputs
# =============================================================================
output "thanos_helm_values" {
  description = "Helm values for Thanos Receiver chart (use with -f flag)"
  value       = one(module.thanos_infrastructure[*].helm_values)
}

# =============================================================================
# Loki Infrastructure Outputs
# =============================================================================

output "loki_kms_key_arn" {
  description = "KMS key ARN for Loki S3 SSE-KMS encryption"
  value       = one(module.loki_infrastructure[*].kms_key_arn)
}

output "loki_distributor_target_group_arn" {
  description = "Target group ARN for Loki Distributor TargetGroupBinding (dedicated RHOBS ALB)"
  value       = one(module.rhobs_api_gateway[*].loki_distributor_target_group_arn)
}

output "loki_query_frontend_target_group_arn" {
  description = "Target group ARN for Loki Query Frontend TargetGroupBinding (dedicated RHOBS ALB)"
  value       = one(module.rhobs_api_gateway[*].loki_query_frontend_target_group_arn)
}

# =============================================================================
# ZOA Outputs
# =============================================================================

# =============================================================================
# SRE UI ALB Outputs
# =============================================================================

output "sre_grafana_target_group_arn" {
  description = "ARN of the Grafana SRE ALB target group"
  value       = try(module.sre_ui_alb[0].grafana_target_group_arn, "")
}

output "sre_argocd_target_group_arn" {
  description = "ARN of the ArgoCD SRE ALB target group"
  value       = try(module.sre_ui_alb[0].argocd_target_group_arn, "")
}

output "sre_prometheus_target_group_arn" {
  description = "ARN of the Prometheus SRE ALB target group"
  value       = try(module.sre_ui_alb[0].prometheus_target_group_arn, "")
}

output "sre_thanos_target_group_arn" {
  description = "ARN of the Thanos Query Frontend SRE ALB target group"
  value       = try(module.sre_ui_alb[0].thanos_target_group_arn, "")
}

output "sre_alb_dns_name" {
  description = "DNS name of the SRE UI ALB"
  value       = try(module.sre_ui_alb[0].alb_dns_name, "")
}

output "sre_domain" {
  description = "SRE base domain (e.g. sre.us-east-1.int0.rosa.devshift.org)"
  value       = try(module.sre_ui_alb[0].sre_domain, "")
}

output "zoa_table_name" {
  description = "DynamoDB table name for ZOA executions"
  value       = var.enable_regional_platform ? module.zoa[0].table_name : null
}

output "zoa_audit_table_name" {
  description = "DynamoDB table name for ZOA audit log"
  value       = var.enable_regional_platform ? module.zoa[0].audit_table_name : null
}

output "zoa_sessions_table_name" {
  description = "DynamoDB table name for ZOA boundary sessions (single table in RC, all clusters)"
  value       = var.enable_regional_platform ? module.zoa[0].sessions_table_name : null
}

output "zoa_breakglass_table_name" {
  description = "DynamoDB table name for ZOA break-glass requests (single table in RC, all clusters)"
  value       = var.enable_regional_platform ? module.zoa[0].breakglass_table_name : null
}

output "zoa_bucket_name" {
  description = "S3 bucket name for ZOA outputs"
  value       = one(module.zoa[*].bucket_name)
}

output "zoa_bucket_arn" {
  description = "S3 bucket ARN for ZOA outputs (used by MC Pod Identity)"
  value       = var.enable_regional_platform ? module.zoa[0].bucket_arn : null
}

output "zoa_kms_key_arn" {
  description = "KMS key ARN for ZOA encryption (used by MC Pod Identity for S3 SSE-KMS)"
  value       = var.enable_regional_platform ? module.zoa[0].kms_key_arn : null
}

output "zoa_uploader_role_arn" {
  description = "ARN of the ZOA uploader role (MC Lambdas assume this for scoped S3 creds)"
  value       = var.enable_regional_platform ? module.zoa[0].uploader_role_arn : null
}

output "zoa_data_access_role_arn" {
  description = "ARN of the ZOA data-access role (MC Lambdas assume this for cross-account DynamoDB+S3)"
  value       = var.enable_regional_platform ? module.zoa[0].data_access_role_arn : null
}

output "zoa_lambda_ecr_url" {
  description = "ECR repository URL for ZOA Lambda (MC appends tag for cross-account pull)"
  value       = var.enable_regional_platform ? module.zoa[0].lambda_ecr_url : null
}

output "zoa_access_lambda_role_arn" {
  description = "ARN of the ZOA Access Lambda execution role (MC boundary IAM trusts this for cross-account ECS)"
  value       = var.enable_regional_platform ? module.zoa_lambda[0].access_lambda_role_arn : null
}

output "zoa_api_function_url" {
  description = "Function URL for the ZOA API Lambda (used by ZOA boundary tasks and CLI)"
  value       = one(module.zoa_lambda[*].api_function_url)
}

output "deployment_name" {
  description = "Logical deployment name (ZOA Access/SSM discovery, DNS). Same value passed to module.zoa_access."
  value       = var.deployment_name
}

output "platform_api_role_arn" {
  description = "Platform API Pod Identity workload role for the installer-role PoC."
  value       = one(aws_iam_role.platform_api[*].arn)
}

output "installer_jump_role_arn" {
  description = "Dedicated jump role trusted by customer installer roles."
  value       = one(aws_iam_role.installer_jump[*].arn)
}

output "account_access_environment_id" {
  description = "Unique environment identifier for installer-role associations."
  value       = var.account_access_environment_id
}

output "account_access_table_arn" {
  description = "Explicit reference to the separately owned shared association table."
  value       = var.account_access_table_arn
}

output "account_access_table_region" {
  description = "Table hosting region, independent of the API/discovery region."
  value       = var.account_access_table_region
}

output "login_oidc_issuer_url" {
  description = "Regional issuer URL for AWS IAM hosted-cluster login."
  value       = one(module.regional_login_oidc[*].issuer_url)
}

output "login_oidc_signing_key_arn" {
  description = "Regional KMS key ARN for AWS IAM hosted-cluster login signing."
  value       = one(module.regional_login_oidc[*].signing_key_arn)
}

output "login_oidc_signing_key_id" {
  description = "Regional AWS IAM login signing key ID published as the JWT kid."
  value       = one(module.regional_login_oidc[*].signing_key_id)
}
