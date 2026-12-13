# =============================================================================
# API Gateway Integrations
#
# HTTP_PROXY forwards requests over VPC Link v2 to the internal load balancer.
# Identity headers are passed to the backend for authorization decisions.
# =============================================================================

# -----------------------------------------------------------------------------
# Proxy Integration: {proxy+}
#
# Forwards requests to the Platform API and preserves the path.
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
  integration_target      = local.backend_arn
  uri                     = "${local.backend_uri}/{proxy}"

  dynamic "tls_config" {
    for_each = var.enable_mtls ? [true] : []
    content {
      # The backend uses a private cert-manager issuer. API Gateway still
      # validates the hostname and expiry against the HTTPS integration URI.
      insecure_skip_verification = true
    }
  }

  depends_on = [aws_lb_listener.platform, aws_lb_listener.platform_nlb]

  # Pass the path parameter through
  request_parameters = {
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
  }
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
  integration_target      = local.backend_arn
  uri                     = "${local.backend_uri}/"

  dynamic "tls_config" {
    for_each = var.enable_mtls ? [true] : []
    content {
      # The backend uses a private cert-manager issuer. API Gateway still
      # validates the hostname and expiry against the HTTPS integration URI.
      insecure_skip_verification = true
    }
  }

  depends_on = [aws_lb_listener.platform, aws_lb_listener.platform_nlb]

  # Forward AWS IAM identity information to the backend
  request_parameters = {
    "integration.request.header.X-Amz-Caller-Arn"       = "context.identity.userArn"
    "integration.request.header.X-Amz-Account-Id"       = "context.identity.accountId"
    "integration.request.header.X-Amz-User-Id"          = "context.identity.user"
    "integration.request.header.X-Amz-Source-Ip"        = "context.identity.sourceIp"
    "integration.request.header.X-Amz-Principal-Org-Id" = "context.identity.principalOrgId"
  }
}
