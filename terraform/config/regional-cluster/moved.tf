# Environments that created disposable authz tables keep them across the rename.
moved {
  from = module.ephemeral_authz_tables
  to   = module.authz_tables
}

# Keep the IAM role and Pod Identity association deployed by main. Add the
# installer permissions without replacing the role or dropping its authz policy.
moved {
  from = aws_iam_role.platform_api_authz[0]
  to   = aws_iam_role.platform_api
}

moved {
  from = aws_eks_pod_identity_association.platform_api_authz[0]
  to   = aws_eks_pod_identity_association.platform_api
}

# enable_regional_platform put count on everything that
# needs the RC EKS cluster or Platform API. These blocks rename existing state
# addresses (X -> X[0]) without destroy/create in AWS.
#
# module.zoa_lambda: #853 removed its count (module.zoa_lambda[0] -> module.zoa_lambda);
# that block is replaced by the reverse below. States still at module.zoa_lambda[0]
# already match the new address; Terraform rejects keeping both (cycle).
moved {
  from = module.vpc
  to   = module.vpc[0]
}

moved {
  from = module.regional_cluster
  to   = module.regional_cluster[0]
}

moved {
  from = module.ecs_bootstrap
  to   = module.ecs_bootstrap[0]
}

moved {
  from = module.api_gateway
  to   = module.api_gateway[0]
}

moved {
  from = module.rhobs_api_gateway
  to   = module.rhobs_api_gateway[0]
}

moved {
  from = module.zoa
  to   = module.zoa[0]
}

moved {
  from = module.zoa_lambda
  to   = module.zoa_lambda[0]
}

moved {
  from = module.zoa_access
  to   = module.zoa_access[0]
}

moved {
  from = module.seaplane_db
  to   = module.seaplane_db[0]
}

moved {
  from = module.cloudwatch_exporter
  to   = module.cloudwatch_exporter[0]
}

moved {
  from = module.aws_load_balancer_controller
  to   = module.aws_load_balancer_controller[0]
}

moved {
  from = module.grafana_cloudwatch_logs
  to   = module.grafana_cloudwatch_logs[0]
}

moved {
  from = module.thanos_infrastructure
  to   = module.thanos_infrastructure[0]
}

moved {
  from = module.loki_infrastructure
  to   = module.loki_infrastructure[0]
}

moved {
  from = aws_iam_role.external_secrets_operator
  to   = aws_iam_role.external_secrets_operator[0]
}

moved {
  from = aws_iam_role_policy.eso_ssm
  to   = aws_iam_role_policy.eso_ssm[0]
}

moved {
  from = aws_iam_role_policy.eso_secretsmanager
  to   = aws_iam_role_policy.eso_secretsmanager[0]
}

moved {
  from = aws_eks_pod_identity_association.external_secrets_operator
  to   = aws_eks_pod_identity_association.external_secrets_operator[0]
}

moved {
  from = aws_iam_role.seaplane_operator
  to   = aws_iam_role.seaplane_operator[0]
}

moved {
  from = aws_eks_pod_identity_association.seaplane_operator
  to   = aws_eks_pod_identity_association.seaplane_operator[0]
}

moved {
  from = aws_iam_role_policy.seaplane_operator_oidc
  to   = aws_iam_role_policy.seaplane_operator_oidc[0]
}

moved {
  from = aws_iam_role_policy.seaplane_operator_secrets
  to   = aws_iam_role_policy.seaplane_operator_secrets[0]
}

moved {
  from = aws_iam_role_policy.seaplane_operator_assume_role
  to   = aws_iam_role_policy.seaplane_operator_assume_role[0]
}

# Upstream #1146 (installer-role PoC) resources, gated with the platform. Chained
# with the platform_api_authz[0] -> platform_api moves above, so states from
# before #1146 (platform_api_authz[0]) and after it (platform_api) both end at
# platform_api[0] without replacement.

moved {
  from = aws_iam_role.platform_api
  to   = aws_iam_role.platform_api[0]
}

moved {
  from = aws_eks_pod_identity_association.platform_api
  to   = aws_eks_pod_identity_association.platform_api[0]
}

moved {
  from = aws_iam_role_policy.platform_api_account_access
  to   = aws_iam_role_policy.platform_api_account_access[0]
}

moved {
  from = aws_iam_role.installer_jump
  to   = aws_iam_role.installer_jump[0]
}

moved {
  from = aws_iam_role_policy.installer_jump
  to   = aws_iam_role_policy.installer_jump[0]
}

moved {
  from = aws_iam_role_policy.seaplane_operator_preflight
  to   = aws_iam_role_policy.seaplane_operator_preflight[0]
}

