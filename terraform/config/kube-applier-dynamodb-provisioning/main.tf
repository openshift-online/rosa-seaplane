provider "aws" {
  region = var.region
  # FedRAMP SC-13 / IA-07: Use FIPS 140-2 validated endpoints when available.
  use_fips_endpoint = can(regex("^(us|us-gov)-", var.region)) ? true : false

  default_tags {
    tags = merge(
      {
        app-code      = var.app_code
        service-name  = "rosa-seaplane"
        service-phase = var.service_phase
        cost-center   = var.cost_center
        environment   = var.environment
        function      = "messaging"
        module        = "kube-applier-dynamodb-provisioning"
      },
      var.eph_prefix != "" ? { ephemeral-prefix = var.eph_prefix } : {}
    )
  }
}

data "aws_caller_identity" "current" {}

# =============================================================================
# kube-applier DynamoDB Tables
#
# Creates the four DynamoDB tables used by kube-applier-aws for this Management
# Cluster. Tables live in the RC account; the MC pipeline provisions them here
# so each MC's lifecycle is self-contained.
# =============================================================================

module "kube_applier_dynamodb" {
  source = "../../modules/kube-applier-dynamodb"

  mc_name           = var.mc_name
  mc_aws_account_id = var.mc_aws_account_id
  enable_pitr       = var.enable_pitr
}

# =============================================================================
# Seaplane-Operator DynamoDB Access (per-MC scoped policy)
#
# Grants the seaplane-operator role access to this MC's DynamoDB tables.
# Each MC pipeline attaches its own policy, replacing the previous monolithic
# policy that enumerated all MCs from the RC config.
# =============================================================================

resource "aws_iam_role_policy" "seaplane_operator_dynamodb" {
  name = "${var.mc_name}-dynamodb-access"
  role = "${var.rc_id}-seaplane-operator"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "DynamoDBWriteSpecs"
        Effect = "Allow"
        Action = [
          "dynamodb:PutItem",
          "dynamodb:UpdateItem",
          "dynamodb:DeleteItem",
          "dynamodb:GetItem",
          "dynamodb:BatchGetItem",
          "dynamodb:Query",
          "dynamodb:Scan"
        ]
        Resource = [
          "arn:aws:dynamodb:${var.region}:${data.aws_caller_identity.current.account_id}:table/${var.mc_name}-specs-*",
          "arn:aws:dynamodb:${var.region}:${data.aws_caller_identity.current.account_id}:table/${var.mc_name}-specs-*/index/*",
        ]
      },
      {
        Sid    = "DynamoDBReadStatus"
        Effect = "Allow"
        Action = [
          "dynamodb:GetItem",
          "dynamodb:BatchGetItem",
          "dynamodb:Query",
          "dynamodb:Scan",
          "dynamodb:DescribeTable"
        ]
        Resource = [
          "arn:aws:dynamodb:${var.region}:${data.aws_caller_identity.current.account_id}:table/${var.mc_name}-status-*",
          "arn:aws:dynamodb:${var.region}:${data.aws_caller_identity.current.account_id}:table/${var.mc_name}-status-*/index/*",
        ]
      }
    ]
  })
}
