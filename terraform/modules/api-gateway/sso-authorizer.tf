# Red Hat SSO Lambda authorizer and its least-privilege SSM access.
locals {
  sso_authorizer_package_dir  = "${path.module}/sso_authorizer/package"
  sso_authorizer_zip          = "${path.module}/sso_authorizer.zip"
  sso_allowlist_parameter_arn = "arn:aws:ssm:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:parameter${var.sso_allowlist_parameter_name}"

  # Include every SSO resource/method/integration/authorizer input in the
  # deployment hash so Terraform publishes a fresh API Gateway deployment.
  # Lambda code is updated in place behind an unversioned authorizer URI;
  # changing its package does not require a new API Gateway deployment.
  sso_deployment_config = var.enable_sso_api ? jsonencode([
    aws_api_gateway_resource.sso[0].id,
    aws_api_gateway_resource.sso[0].path_part,
    aws_api_gateway_resource.sso_proxy[0].id,
    aws_api_gateway_resource.sso_proxy[0].path_part,
    aws_api_gateway_method.sso_root[0].id,
    aws_api_gateway_method.sso_root[0].http_method,
    aws_api_gateway_method.sso_root[0].authorization,
    aws_api_gateway_method.sso_root[0].authorizer_id,
    aws_api_gateway_method.sso_proxy[0].id,
    aws_api_gateway_method.sso_proxy[0].http_method,
    aws_api_gateway_method.sso_proxy[0].authorization,
    aws_api_gateway_method.sso_proxy[0].authorizer_id,
    aws_api_gateway_method.sso_proxy[0].request_parameters,
    aws_api_gateway_integration.sso_root[0].id,
    aws_api_gateway_integration.sso_root[0].type,
    aws_api_gateway_integration.sso_root[0].integration_http_method,
    aws_api_gateway_integration.sso_root[0].connection_id,
    aws_api_gateway_integration.sso_root[0].integration_target,
    aws_api_gateway_integration.sso_root[0].uri,
    aws_api_gateway_integration.sso_root[0].request_parameters,
    aws_api_gateway_integration.sso_proxy[0].id,
    aws_api_gateway_integration.sso_proxy[0].type,
    aws_api_gateway_integration.sso_proxy[0].integration_http_method,
    aws_api_gateway_integration.sso_proxy[0].connection_id,
    aws_api_gateway_integration.sso_proxy[0].integration_target,
    aws_api_gateway_integration.sso_proxy[0].uri,
    aws_api_gateway_integration.sso_proxy[0].request_parameters,
    aws_api_gateway_authorizer.sso[0].id,
    aws_api_gateway_authorizer.sso[0].type,
    aws_api_gateway_authorizer.sso[0].authorizer_uri,
    aws_api_gateway_authorizer.sso[0].identity_source,
    aws_api_gateway_authorizer.sso[0].authorizer_result_ttl_in_seconds,
  ]) : "disabled"
}

data "archive_file" "sso_authorizer" {
  count = var.enable_sso_api ? 1 : 0

  type        = "zip"
  source_dir  = data.external.sso_authorizer_package[0].result.package_dir
  output_path = local.sso_authorizer_zip
  excludes    = [".requirements.sha256"]

  depends_on = [data.external.sso_authorizer_package]
}

data "external" "sso_authorizer_package" {
  count = var.enable_sso_api ? 1 : 0

  program = ["bash", "${path.module}/sso_authorizer/package_for_terraform.sh"]
  query = {
    output_dir = local.sso_authorizer_package_dir
  }
}

resource "aws_iam_role" "sso_authorizer" {
  count = var.enable_sso_api ? 1 : 0

  name = "${var.regional_id}-sso-authorizer"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })

  tags = merge(local.common_tags, {
    Name = "${var.regional_id}-sso-authorizer"
  })
}

resource "aws_iam_role_policy_attachment" "sso_authorizer_logs" {
  count = var.enable_sso_api ? 1 : 0

  role       = aws_iam_role.sso_authorizer[0].name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

resource "aws_iam_role_policy" "sso_authorizer_allowlist" {
  count = var.enable_sso_api ? 1 : 0

  name = "${var.regional_id}-sso-authorizer-allowlist"
  role = aws_iam_role.sso_authorizer[0].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["ssm:GetParameter"]
      Resource = local.sso_allowlist_parameter_arn
    }]
  })
}

resource "aws_cloudwatch_log_group" "sso_authorizer" {
  count = var.enable_sso_api ? 1 : 0

  name              = "/aws/lambda/${var.regional_id}-sso-authorizer"
  retention_in_days = 365
  kms_key_id        = aws_kms_key.api_gateway_logs.arn

  tags = merge(local.common_tags, {
    Name = "${var.regional_id}-sso-authorizer-logs"
  })
}

resource "aws_lambda_function" "sso_authorizer" {
  count = var.enable_sso_api ? 1 : 0

  function_name    = "${var.regional_id}-sso-authorizer"
  description      = "Validates Red Hat SSO tokens and allowlisted organizations for the Platform API"
  role             = aws_iam_role.sso_authorizer[0].arn
  runtime          = "python3.12"
  handler          = "authorizer.handler"
  filename         = data.archive_file.sso_authorizer[0].output_path
  source_code_hash = data.archive_file.sso_authorizer[0].output_base64sha256
  architectures    = ["x86_64"]
  memory_size      = 128
  timeout          = 20

  environment {
    variables = {
      RH_SSO_ENVIRONMENT          = var.sso_environment
      RH_SSO_AUDIENCE             = "cloud-services"
      ALLOWLIST_PARAMETER_NAME    = var.sso_allowlist_parameter_name
      JWKS_CACHE_TTL_SECONDS      = tostring(var.sso_jwks_cache_ttl_seconds)
      ALLOWLIST_CACHE_TTL_SECONDS = tostring(var.sso_allowlist_cache_ttl_seconds)
    }
  }

  depends_on = [
    aws_iam_role_policy_attachment.sso_authorizer_logs,
    aws_iam_role_policy.sso_authorizer_allowlist,
    aws_cloudwatch_log_group.sso_authorizer,
  ]

  tags = merge(local.common_tags, {
    Name = "${var.regional_id}-sso-authorizer"
  })
}

resource "aws_lambda_permission" "sso_authorizer_apigateway" {
  count = var.enable_sso_api ? 1 : 0

  statement_id  = "AllowApiGatewaySSOAuthorizerInvoke"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.sso_authorizer[0].function_name
  principal     = "apigateway.amazonaws.com"
  # API Gateway invokes a Lambda authorizer using the API's authorizer ARN,
  # not the resource/method ARN used for the downstream integration.
  source_arn = "${aws_api_gateway_rest_api.main.execution_arn}/authorizers/${aws_api_gateway_authorizer.sso[0].id}"
}

resource "aws_api_gateway_authorizer" "sso" {
  count = var.enable_sso_api ? 1 : 0

  name                             = "${var.regional_id}-sso-authorizer"
  rest_api_id                      = aws_api_gateway_rest_api.main.id
  type                             = "REQUEST"
  authorizer_uri                   = "arn:aws:apigateway:${data.aws_region.current.region}:lambda:path/2015-03-31/functions/${aws_lambda_function.sso_authorizer[0].arn}/invocations"
  identity_source                  = "method.request.header.Cookie,method.request.header.X-Amz-Caller-Arn"
  authorizer_result_ttl_in_seconds = 0

}

resource "aws_api_gateway_resource" "sso" {
  count = var.enable_sso_api ? 1 : 0

  rest_api_id = aws_api_gateway_rest_api.main.id
  parent_id   = aws_api_gateway_rest_api.main.root_resource_id
  path_part   = "sso"
}

resource "aws_api_gateway_resource" "sso_proxy" {
  count = var.enable_sso_api ? 1 : 0

  rest_api_id = aws_api_gateway_rest_api.main.id
  parent_id   = aws_api_gateway_resource.sso[0].id
  path_part   = "{proxy+}"
}

resource "aws_api_gateway_method" "sso_root" {
  count = var.enable_sso_api ? 1 : 0

  rest_api_id   = aws_api_gateway_rest_api.main.id
  resource_id   = aws_api_gateway_resource.sso[0].id
  http_method   = "ANY"
  authorization = "CUSTOM"
  authorizer_id = aws_api_gateway_authorizer.sso[0].id
}

resource "aws_api_gateway_method" "sso_proxy" {
  count = var.enable_sso_api ? 1 : 0

  rest_api_id   = aws_api_gateway_rest_api.main.id
  resource_id   = aws_api_gateway_resource.sso_proxy[0].id
  http_method   = "ANY"
  authorization = "CUSTOM"
  authorizer_id = aws_api_gateway_authorizer.sso[0].id

  request_parameters = {
    "method.request.path.proxy" = true
  }
}
