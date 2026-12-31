# =============================================================================
# API Gateway Integrations
#
# HTTP_PROXY integration forwards requests to the internal ALB via VPC Link.
# Identity headers are passed to the backend for authorization decisions.
# =============================================================================

locals {
  gateway_audit_request_parameters = {
    "integration.request.header.X-Seaplane-Gateway-Request-Id"          = "context.requestId"
    "integration.request.header.X-Seaplane-Gateway-Extended-Request-Id" = "context.extendedRequestId"
  }
}

# -----------------------------------------------------------------------------
# Proxy Integration: {proxy+}
#
# Forwards all requests to the ALB, preserving the path.
# Passes AWS IAM identity information in headers.
# -----------------------------------------------------------------------------

resource "aws_api_gateway_integration" "proxy" {
  rest_api_id             = aws_api_gateway_rest_api.main.id
  resource_id             = aws_api_gateway_resource.proxy.id
  http_method             = aws_api_gateway_method.proxy.http_method
  type                    = "HTTP_PROXY"
  integration_http_method = "ANY"
  connection_type         = "VPC_LINK"
  connection_id           = aws_apigatewayv2_vpc_link.main.id
  integration_target      = aws_lb.platform.arn # Required for VPC Link v2 + ALB
  uri                     = "http://${aws_lb.platform.dns_name}/{proxy}"

  # Pass the path parameter through
  request_parameters = merge({
    "integration.request.path.proxy" = "method.request.path.proxy"

    # Forward AWS IAM identity information to the backend.
    # FedRAMP IA-08(01): When SAML-federated PIV/CAC users authenticate via
    # IAM Identity Center, the userArn reflects the federated principal (e.g.,
    # arn:aws:sts::ACCOUNT:assumed-role/piv-customer/USERNAME). The backend
    # must validate that the assumed role is from the piv-federation module and
    # not a direct IAM user, enforcing the PIV credential chain for non-org users.
    "integration.request.header.X-Amz-Caller-Arn"       = "context.identity.userArn"
    "integration.request.header.X-Amz-Account-Id"       = "context.identity.accountId"
    "integration.request.header.X-Amz-User-Id"          = "context.identity.user"
    "integration.request.header.X-Amz-Source-Ip"        = "context.identity.sourceIp"
    "integration.request.header.X-Amz-Principal-Org-Id" = "context.identity.principalOrgId"
  }, local.gateway_audit_request_parameters)
}

# -----------------------------------------------------------------------------
# Root Integration: /
#
# Handles requests to the root path.
# -----------------------------------------------------------------------------

resource "aws_api_gateway_integration" "root" {
  rest_api_id             = aws_api_gateway_rest_api.main.id
  resource_id             = aws_api_gateway_rest_api.main.root_resource_id
  http_method             = aws_api_gateway_method.root.http_method
  type                    = "HTTP_PROXY"
  integration_http_method = "ANY"
  connection_type         = "VPC_LINK"
  connection_id           = aws_apigatewayv2_vpc_link.main.id
  integration_target      = aws_lb.platform.arn # Required for VPC Link v2 + ALB
  uri                     = "http://${aws_lb.platform.dns_name}/"

  # Forward AWS IAM identity information to the backend
  request_parameters = merge({
    "integration.request.header.X-Amz-Caller-Arn"       = "context.identity.userArn"
    "integration.request.header.X-Amz-Account-Id"       = "context.identity.accountId"
    "integration.request.header.X-Amz-User-Id"          = "context.identity.user"
    "integration.request.header.X-Amz-Source-Ip"        = "context.identity.sourceIp"
    "integration.request.header.X-Amz-Principal-Org-Id" = "context.identity.principalOrgId"
  }, local.gateway_audit_request_parameters)
}

# SSO proxy integrations deliberately use authorizer context for identity and
# the gateway's source IP for Cedar context. Cookie and Authorization are blanked
# after credential validation so the SSO token never reaches Platform API. The
# /sso prefix is removed by mapping only the {proxy} tail.
resource "aws_api_gateway_integration" "sso_proxy" {
  count = var.enable_sso_api ? 1 : 0

  rest_api_id             = aws_api_gateway_rest_api.main.id
  resource_id             = aws_api_gateway_resource.sso_proxy[0].id
  http_method             = aws_api_gateway_method.sso_proxy[0].http_method
  type                    = "HTTP_PROXY"
  integration_http_method = "ANY"
  connection_type         = "VPC_LINK"
  connection_id           = aws_apigatewayv2_vpc_link.main.id
  integration_target      = aws_lb.platform.arn
  uri                     = "http://${aws_lb.platform.dns_name}/{proxy}"

  request_parameters = {
    "integration.request.path.proxy"              = "method.request.path.proxy"
    "integration.request.header.X-Amz-Caller-Arn" = "context.authorizer.callerArn"
    "integration.request.header.X-Amz-Account-Id" = "context.authorizer.accountId"
    "integration.request.header.X-Amz-Source-Ip"  = "context.identity.sourceIp"
    "integration.request.header.Cookie"           = "''"
    "integration.request.header.Authorization"    = "''"
  }
}

resource "aws_api_gateway_integration" "sso_root" {
  count = var.enable_sso_api ? 1 : 0

  rest_api_id             = aws_api_gateway_rest_api.main.id
  resource_id             = aws_api_gateway_resource.sso[0].id
  http_method             = aws_api_gateway_method.sso_root[0].http_method
  type                    = "HTTP_PROXY"
  integration_http_method = "ANY"
  connection_type         = "VPC_LINK"
  connection_id           = aws_apigatewayv2_vpc_link.main.id
  integration_target      = aws_lb.platform.arn
  uri                     = "http://${aws_lb.platform.dns_name}/"

  request_parameters = {
    "integration.request.header.X-Amz-Caller-Arn" = "context.authorizer.callerArn"
    "integration.request.header.X-Amz-Account-Id" = "context.authorizer.accountId"
    "integration.request.header.X-Amz-Source-Ip"  = "context.identity.sourceIp"
    "integration.request.header.Cookie"           = "''"
    "integration.request.header.Authorization"    = "''"
  }
}
