variable "authz_tables" {
  description = "Same-account, same-region authz table names, created in this RC state. Null creates no tables and omits the authz-table policy from the Platform API role."
  type = object({
    policies = string
    global   = string
    regional = string
  })
  default = null
  validation {
    condition = var.authz_tables == null ? true : (
      length(distinct(values(var.authz_tables))) == 3 && alltrue([
        for name in values(var.authz_tables) : can(regex("^[A-Za-z0-9_.-]{3,255}$", name))
      ])
    )
    error_message = "Supply three distinct valid DynamoDB table names, not ARNs."
  }
}

variable "authz_dynamodb_deletion_protection" {
  description = "Enable deletion protection, PITR, and janitor exclusion for the authz DynamoDB tables"
  type        = bool
  default     = true
}

# Like seaplane_db and ZOA tables: protected in production, disposable elsewhere.
module "authz_tables" {
  count            = var.enable_regional_platform && var.authz_tables != null ? 1 : 0
  source           = "../../modules/authz-tables"
  table_names      = var.authz_tables
  enable_retention = var.authz_dynamodb_deletion_protection
}

data "aws_partition" "current" {}

locals {
  authz_tables = var.authz_tables == null ? {} : var.authz_tables
  authz_table_arns = [for name in values(local.authz_tables) :
    "arn:${data.aws_partition.current.partition}:dynamodb:${var.region}:${data.aws_caller_identity.current.account_id}:table/${name}"
  ]
}

resource "aws_iam_role_policy" "platform_api_authz" {
  count = var.enable_regional_platform && var.authz_tables != null ? 1 : 0
  name  = "authz-tables"
  role  = aws_iam_role.platform_api[0].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      # DynamoDB transactions authorize their constituent item operations.
      Action = [
        "dynamodb:GetItem", "dynamodb:BatchGetItem", "dynamodb:Query",
        "dynamodb:PutItem", "dynamodb:DeleteItem", "dynamodb:ConditionCheckItem"
      ]
      Resource = local.authz_table_arns
    }]
  })
}

# Signing permission for AWS IAM hosted-cluster login tokens. The key policy on
# the regional login issuer denies kms:Sign to everyone but this role.
resource "aws_iam_role_policy" "platform_api_login_signing" {
  count = var.enable_regional_platform && var.authz_tables != null ? 1 : 0
  name  = "cluster-login-signing"
  role  = aws_iam_role.platform_api[0].id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "kms:Sign"
      Resource = one(module.regional_login_oidc[*].signing_key_arn)
      Condition = {
        StringEquals = { "kms:SigningAlgorithm" = "RSASSA_PKCS1_V1_5_SHA_256" }
      }
    }]
  })
}
