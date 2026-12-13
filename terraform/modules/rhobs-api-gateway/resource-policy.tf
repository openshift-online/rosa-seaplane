# =============================================================================
# RHOBS API Gateway Resource Policy
#
# Thanos (metrics):
# - POST /api/v1/receive: Management cluster Prometheus roles when hardening is enabled
# - GET /api/v1/query, /api/v1/query_range, /api/v1/rules: RC account only (E2E tests, internal tooling)
#
# Loki (logs):
# - POST /loki/api/v1/push: Management cluster log forwarder roles when hardening is enabled
# - GET /loki/api/v1/query, /loki/api/v1/query_range: RC account only (E2E tests, internal tooling)
# =============================================================================

data "aws_organizations_organization" "current" {}

resource "aws_api_gateway_rest_api_policy" "rhobs" {
  rest_api_id = aws_api_gateway_rest_api.rhobs.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat([
      {
        Sid    = "AllowOrgMetricsIngestion"
        Effect = "Allow"
        Principal = {
          AWS = "*"
        }
        Action   = "execute-api:Invoke"
        Resource = "arn:aws:execute-api:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:${aws_api_gateway_rest_api.rhobs.id}/*/POST/api/v1/receive"
        Condition = merge(
          {
            StringEquals = {
              "aws:PrincipalOrgID" = data.aws_organizations_organization.current.id
            }
          },
          var.enable_ingress_hardening ? {
            ArnEquals = { "aws:PrincipalArn" = var.management_cluster_roles.prometheus }
          } : {}
        )
      },
      {
        Sid    = "AllowOrgLogsIngestion"
        Effect = "Allow"
        Principal = {
          AWS = "*"
        }
        Action   = "execute-api:Invoke"
        Resource = "arn:aws:execute-api:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:${aws_api_gateway_rest_api.rhobs.id}/*/POST/loki/api/v1/push"
        Condition = merge(
          {
            StringEquals = {
              "aws:PrincipalOrgID" = data.aws_organizations_organization.current.id
            }
          },
          var.enable_ingress_hardening ? {
            ArnEquals = { "aws:PrincipalArn" = var.management_cluster_roles.loki }
          } : {}
        )
      },
      {
        Sid    = "AllowRCAccountQuery"
        Effect = "Allow"
        Principal = {
          AWS = "*"
        }
        Action = "execute-api:Invoke"
        Resource = [
          "arn:aws:execute-api:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:${aws_api_gateway_rest_api.rhobs.id}/*/GET/api/v1/query",
          "arn:aws:execute-api:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:${aws_api_gateway_rest_api.rhobs.id}/*/GET/api/v1/query_range",
          "arn:aws:execute-api:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:${aws_api_gateway_rest_api.rhobs.id}/*/GET/api/v1/rules",
          "arn:aws:execute-api:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:${aws_api_gateway_rest_api.rhobs.id}/*/GET/loki/api/v1/query",
          "arn:aws:execute-api:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:${aws_api_gateway_rest_api.rhobs.id}/*/GET/loki/api/v1/query_range"
        ]
        Condition = {
          StringEquals = {
            "aws:PrincipalAccount" = data.aws_caller_identity.current.account_id
          }
        }
      },
      ], var.enable_ingress_hardening ? [
      for route, roles in {
        "api/v1/receive"   = var.management_cluster_roles.prometheus
        "loki/api/v1/push" = var.management_cluster_roles.loki
        } : {
        Effect    = "Deny"
        Principal = "*"
        Action    = "execute-api:Invoke"
        Resource  = "arn:aws:execute-api:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:${aws_api_gateway_rest_api.rhobs.id}/*/POST/${route}"
        Condition = {
          ArnNotEquals = { "aws:PrincipalArn" = roles }
        }
      }
    ] : [])
  })
}
