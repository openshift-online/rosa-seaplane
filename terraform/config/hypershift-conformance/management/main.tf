# =============================================================================
# hypershift-conformance management cluster (CI only)
#
# A Seaplane-shaped EKS management cluster with a public API endpoint and no
# regional cluster: HyperShift's OIDC bucket/CloudFront and the external-dns
# zone live in this account. Reuses the production modules with different
# inputs. See ci/hypershift-conformance/README.md.
# =============================================================================

locals {
  management_id = "hypershift-eks-${var.run_id}"
  hcp_dns_zone  = "${var.run_id}.${var.dns_parent_domain}"

  # OIDC role ARNs built from the regional-oidc naming (<regional_id>-oidc-writer /
  # -oidc-key-reader) so they are known at plan time: hypershift-oidc uses them in
  # count. Same approach as scripts/buildspec/provision-infra-mc.sh.
  oidc_role_arn_prefix     = "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:role/${local.management_id}"
  oidc_writer_role_arn     = "${local.oidc_role_arn_prefix}-oidc-writer"
  oidc_key_reader_role_arn = "${local.oidc_role_arn_prefix}-oidc-key-reader"

  run_tags = {
    "hypershift-eks/run-id" = var.run_id
    "expiration"            = var.expiration
  }
}

provider "aws" {
  region = var.region
  # FedRAMP SC-13 / IA-07: FIPS endpoints where available (US and GovCloud only).
  use_fips_endpoint = can(regex("^(us|us-gov)-", var.region)) ? true : false

  default_tags {
    tags = merge(
      {
        app-code      = var.app_code
        service-phase = var.service_phase
        cost-center   = var.cost_center
        environment   = var.environment
      },
      local.run_tags
    )
  }
}

# Control (central) account: only the NS delegation from the environment zone.
provider "aws" {
  alias   = "control"
  region  = var.region
  profile = var.control_aws_profile

  default_tags {
    tags = local.run_tags
  }
}

data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

# =============================================================================
# Network and cluster
# =============================================================================

module "vpc" {
  source = "../../../modules/vpc"

  resource_name_base = local.management_id

  hcp_slot_count = var.hcp_slot_count
  hcp_slot_cidrs = var.hcp_slot_cidrs
}

module "management_cluster" {
  source = "../../../modules/eks-cluster"

  cluster_id                      = local.management_id
  vpc_id                          = module.vpc.vpc_id
  private_subnet_ids              = module.vpc.private_subnet_ids
  control_plane_subnet_ids        = module.vpc.eks_control_plane_subnet_ids
  cluster_security_group_id       = module.vpc.cluster_security_group_id
  vpc_endpoints_security_group_id = module.vpc.vpc_endpoints_security_group_id

  worker_node_ami_id           = var.worker_node_ami_id
  worker_node_root_volume_size = var.worker_node_root_volume_size

  hcp_slot_subnet_arns = module.vpc.hcp_slot_subnet_arns

  # CI only: reach the API from Prow and laptops (auth-gated).
  endpoint_public_access = true
  public_access_cidrs    = var.public_access_cidrs
}

# ArgoCD bootstrap (same mechanism as production MCs).
module "ecs_bootstrap" {
  source = "../../../modules/ecs-bootstrap"

  vpc_id                        = module.vpc.vpc_id
  private_subnets               = module.vpc.private_subnet_ids
  eks_cluster_arn               = module.management_cluster.cluster_arn
  eks_cluster_name              = module.management_cluster.cluster_name
  eks_cluster_security_group_id = module.vpc.cluster_security_group_id
  cluster_id                    = local.management_id
  container_image               = var.container_image

  repository_url    = var.repository_url
  repository_branch = var.repository_branch

  hypershift_operator_image = var.hypershift_operator_image
}

# =============================================================================
# HyperShift OIDC (bucket + CloudFront in this account, no RC)
# =============================================================================

module "regional_oidc" {
  source = "../../../modules/regional-oidc"

  regional_id   = local.management_id
  bucket_name   = "${local.management_id}-oidc-${data.aws_caller_identity.current.account_id}"
  mc_ou_path    = var.mc_ou_path
  force_destroy = true
}

module "hypershift_oidc" {
  source = "../../../modules/hypershift-oidc"

  cluster_id       = local.management_id
  eks_cluster_name = module.management_cluster.cluster_name

  oidc_bucket_name         = module.regional_oidc.bucket_name
  oidc_bucket_arn          = module.regional_oidc.bucket_arn
  oidc_bucket_region       = module.regional_oidc.bucket_region
  oidc_writer_role_arn     = local.oidc_writer_role_arn
  oidc_key_reader_role_arn = local.oidc_key_reader_role_arn
  oidc_cloudfront_domain   = module.regional_oidc.cloudfront_domain_name

  # Per-run secret: delete immediately on destroy so a run ID can be reused.
  secret_recovery_window_in_days = 0

  # The role ARNs above are computed, not module outputs; keep the ordering.
  depends_on = [module.regional_oidc]
}

# =============================================================================
# HCP service DNS: per-run zone, delegated from the environment zone
# =============================================================================

resource "aws_route53_zone" "hcp" {
  name          = local.hcp_dns_zone
  force_destroy = true

  tags = {
    function = "dns"
    module   = "hypershift-conformance"
  }
}

data "aws_route53_zone" "environment" {
  provider = aws.control

  name         = var.environment_domain
  private_zone = false
}

resource "aws_route53_record" "hcp_delegation" {
  provider = aws.control

  zone_id = data.aws_route53_zone.environment.zone_id
  name    = local.hcp_dns_zone
  type    = "NS"
  ttl     = 300
  records = aws_route53_zone.hcp.name_servers
}

# external-dns / cert-manager write to the run zone directly (no RC role).
module "dns_pod_identity" {
  source = "../../../modules/dns-pod-identity"

  management_id    = local.management_id
  eks_cluster_name = module.management_cluster.cluster_name
  hosted_zone_ids  = [aws_route53_zone.hcp.zone_id]
}
