locals {
  backend_listener_port = var.enable_ingress_hardening ? 443 : 80
  backend_uri           = var.enable_ingress_hardening ? "https://${var.backend_server_name}:443" : "http://${aws_lb.rhobs.dns_name}"
}

# =============================================================================
# API Gateway Integrations
#
# HTTP_PROXY integration forwards requests to the internal ALB via VPC Link,
# passing backend status codes through transparently. This ensures Prometheus
# remote_write clients see real 4xx/5xx responses for retry/backoff.
# =============================================================================

# -----------------------------------------------------------------------------
# Thanos Receive: POST /api/v1/receive
#
# Accepts Prometheus remote_write payloads from Management Clusters.
# No tenant header is injected — Thanos Receive stores all metrics under its
# default tenant, and cluster identity is carried by metric labels.
# -----------------------------------------------------------------------------

resource "aws_api_gateway_method" "thanos_receive" {
  rest_api_id   = aws_api_gateway_rest_api.rhobs.id
  resource_id   = aws_api_gateway_resource.api_v1_receive.id
  http_method   = "POST"
  authorization = "AWS_IAM"

  request_parameters = {
    "method.request.header.Content-Type"     = false
    "method.request.header.Content-Encoding" = false
  }
}

resource "aws_api_gateway_integration" "thanos_receive" {
  rest_api_id             = aws_api_gateway_rest_api.rhobs.id
  resource_id             = aws_api_gateway_resource.api_v1_receive.id
  http_method             = aws_api_gateway_method.thanos_receive.http_method
  type                    = "HTTP_PROXY"
  integration_http_method = "POST"
  connection_type         = "VPC_LINK"
  connection_id           = aws_apigatewayv2_vpc_link.rhobs.id
  integration_target      = aws_lb.rhobs.arn
  uri                     = "${local.backend_uri}/api/v1/receive"

  depends_on = [aws_lb_listener.rhobs]
}

# -----------------------------------------------------------------------------
# Thanos Query: GET /api/v1/query
#
# Exposes PromQL instant queries for E2E tests and internal tooling.
# Restricted to the RC account only via resource policy.
# -----------------------------------------------------------------------------

resource "aws_api_gateway_method" "thanos_query" {
  rest_api_id   = aws_api_gateway_rest_api.rhobs.id
  resource_id   = aws_api_gateway_resource.api_v1_query.id
  http_method   = "GET"
  authorization = "AWS_IAM"
}

resource "aws_api_gateway_integration" "thanos_query" {
  rest_api_id             = aws_api_gateway_rest_api.rhobs.id
  resource_id             = aws_api_gateway_resource.api_v1_query.id
  http_method             = aws_api_gateway_method.thanos_query.http_method
  type                    = "HTTP_PROXY"
  integration_http_method = "GET"
  connection_type         = "VPC_LINK"
  connection_id           = aws_apigatewayv2_vpc_link.rhobs.id
  integration_target      = aws_lb.rhobs.arn
  uri                     = "${local.backend_uri}/api/v1/query"

  depends_on = [aws_lb_listener.rhobs]
}

# -----------------------------------------------------------------------------
# Thanos Rules: GET /api/v1/rules
#
# Exposes alerting and recording rule status for E2E tests.
# Restricted to the RC account only via resource policy.
# -----------------------------------------------------------------------------

resource "aws_api_gateway_method" "thanos_rules" {
  rest_api_id   = aws_api_gateway_rest_api.rhobs.id
  resource_id   = aws_api_gateway_resource.api_v1_rules.id
  http_method   = "GET"
  authorization = "AWS_IAM"
}

resource "aws_api_gateway_integration" "thanos_rules" {
  rest_api_id             = aws_api_gateway_rest_api.rhobs.id
  resource_id             = aws_api_gateway_resource.api_v1_rules.id
  http_method             = aws_api_gateway_method.thanos_rules.http_method
  type                    = "HTTP_PROXY"
  integration_http_method = "GET"
  connection_type         = "VPC_LINK"
  connection_id           = aws_apigatewayv2_vpc_link.rhobs.id
  integration_target      = aws_lb.rhobs.arn
  uri                     = "${local.backend_uri}/api/v1/rules"

  depends_on = [aws_lb_listener.rhobs]
}

# -----------------------------------------------------------------------------
# Thanos Query Range: GET /api/v1/query_range
# -----------------------------------------------------------------------------

resource "aws_api_gateway_method" "thanos_query_range" {
  rest_api_id   = aws_api_gateway_rest_api.rhobs.id
  resource_id   = aws_api_gateway_resource.api_v1_query_range.id
  http_method   = "GET"
  authorization = "AWS_IAM"
}

resource "aws_api_gateway_integration" "thanos_query_range" {
  rest_api_id             = aws_api_gateway_rest_api.rhobs.id
  resource_id             = aws_api_gateway_resource.api_v1_query_range.id
  http_method             = aws_api_gateway_method.thanos_query_range.http_method
  type                    = "HTTP_PROXY"
  integration_http_method = "GET"
  connection_type         = "VPC_LINK"
  connection_id           = aws_apigatewayv2_vpc_link.rhobs.id
  integration_target      = aws_lb.rhobs.arn
  uri                     = "${local.backend_uri}/api/v1/query_range"

  depends_on = [aws_lb_listener.rhobs]
}

# -----------------------------------------------------------------------------
# Loki Push: POST /loki/api/v1/push
#
# Accepts log push payloads from MC Vector (via sigv4-proxy).
# Uses protobuf with snappy compression (same binary_media_types as Thanos).
# -----------------------------------------------------------------------------

resource "aws_api_gateway_method" "loki_push" {
  rest_api_id   = aws_api_gateway_rest_api.rhobs.id
  resource_id   = aws_api_gateway_resource.loki_api_v1_push.id
  http_method   = "POST"
  authorization = "AWS_IAM"

  request_parameters = {
    "method.request.header.Content-Type" = false
  }
}

resource "aws_api_gateway_integration" "loki_push" {
  rest_api_id             = aws_api_gateway_rest_api.rhobs.id
  resource_id             = aws_api_gateway_resource.loki_api_v1_push.id
  http_method             = aws_api_gateway_method.loki_push.http_method
  type                    = "HTTP_PROXY"
  integration_http_method = "POST"
  connection_type         = "VPC_LINK"
  connection_id           = aws_apigatewayv2_vpc_link.rhobs.id
  integration_target      = aws_lb.rhobs.arn
  uri                     = "${local.backend_uri}/loki/api/v1/push"

  depends_on = [aws_lb_listener.rhobs]
}

# -----------------------------------------------------------------------------
# Loki Query: GET /loki/api/v1/query
#
# Exposes LogQL instant queries for E2E tests and internal tooling.
# Restricted to the RC account only via resource policy.
# -----------------------------------------------------------------------------

resource "aws_api_gateway_method" "loki_query" {
  rest_api_id   = aws_api_gateway_rest_api.rhobs.id
  resource_id   = aws_api_gateway_resource.loki_api_v1_query.id
  http_method   = "GET"
  authorization = "AWS_IAM"
}

resource "aws_api_gateway_integration" "loki_query" {
  rest_api_id             = aws_api_gateway_rest_api.rhobs.id
  resource_id             = aws_api_gateway_resource.loki_api_v1_query.id
  http_method             = aws_api_gateway_method.loki_query.http_method
  type                    = "HTTP_PROXY"
  integration_http_method = "GET"
  connection_type         = "VPC_LINK"
  connection_id           = aws_apigatewayv2_vpc_link.rhobs.id
  integration_target      = aws_lb.rhobs.arn
  uri                     = "${local.backend_uri}/loki/api/v1/query"

  depends_on = [aws_lb_listener.rhobs]
}

# -----------------------------------------------------------------------------
# Loki Query Range: GET /loki/api/v1/query_range
# -----------------------------------------------------------------------------

resource "aws_api_gateway_method" "loki_query_range" {
  rest_api_id   = aws_api_gateway_rest_api.rhobs.id
  resource_id   = aws_api_gateway_resource.loki_api_v1_query_range.id
  http_method   = "GET"
  authorization = "AWS_IAM"
}

resource "aws_api_gateway_integration" "loki_query_range" {
  rest_api_id             = aws_api_gateway_rest_api.rhobs.id
  resource_id             = aws_api_gateway_resource.loki_api_v1_query_range.id
  http_method             = aws_api_gateway_method.loki_query_range.http_method
  type                    = "HTTP_PROXY"
  integration_http_method = "GET"
  connection_type         = "VPC_LINK"
  connection_id           = aws_apigatewayv2_vpc_link.rhobs.id
  integration_target      = aws_lb.rhobs.arn
  uri                     = "${local.backend_uri}/loki/api/v1/query_range"

  depends_on = [aws_lb_listener.rhobs]
}
