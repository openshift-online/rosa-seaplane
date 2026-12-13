locals {
  enable_gateway_security_alerts = var.enable_api_gateway_mtls && var.enable_sns_alerting
  gateway_certificate_alarm_name = "${var.regional_id}-gateway-client-cert-expiry"
  gateway_certificate_alarm_arn  = "arn:${data.aws_partition.current.partition}:cloudwatch:${var.region}:${data.aws_caller_identity.current.account_id}:alarm:${local.gateway_certificate_alarm_name}"
  gateway_pipeline_session_arn   = "arn:${data.aws_partition.current.partition}:sts::${data.aws_caller_identity.current.account_id}:assumed-role/${var.api_gateway_admin_role_name}/"
  unexpected_gateway_actor = [
    { arn = [{ "anything-but" = { prefix = local.gateway_pipeline_session_arn } }] },
    { arn = [{ exists = false }] },
  ]
  gateway_security_tags = {
    function = "observability"
    module   = "regional-cluster"
  }
}

resource "aws_cloudwatch_event_rule" "gateway_admin_write" {
  count       = local.enable_gateway_security_alerts ? 1 : 0
  name        = "${var.regional_id}-gateway-admin-write"
  description = "REST API control plane write from outside the regional deployment role"
  tags        = local.gateway_security_tags

  event_pattern = jsonencode({
    source        = ["aws.apigateway"]
    "detail-type" = ["AWS API Call via CloudTrail"]
    detail = {
      eventSource = ["apigateway.amazonaws.com"]
      eventName = [
        "CreateRestApi", "UpdateRestApi", "DeleteRestApi",
        "CreateDeployment", "CreateStage", "UpdateStage", "DeleteStage",
        "PutIntegration", "UpdateIntegration", "DeleteIntegration",
        "PutMethod", "UpdateMethod", "DeleteMethod",
      ]
      userIdentity = { "$or" = local.unexpected_gateway_actor }
    }
  })
}

resource "aws_cloudwatch_event_rule" "gateway_client_certificate_write" {
  count       = local.enable_gateway_security_alerts ? 1 : 0
  name        = "${var.regional_id}-gateway-certificate-write"
  description = "Unexpected gateway certificate issuance or a gateway client key export request"
  tags        = local.gateway_security_tags

  event_pattern = jsonencode({
    source        = ["aws.acm-pca", "aws.acm"]
    "detail-type" = ["AWS API Call via CloudTrail"]
    detail = {
      "$or" = [
        {
          eventSource       = ["acm-pca.amazonaws.com", "acm.amazonaws.com"]
          eventName         = ["IssueCertificate", "RequestCertificate"]
          requestParameters = { certificateAuthorityArn = [var.api_gateway_client_ca_arn] }
          userIdentity = {
            "$or" = local.unexpected_gateway_actor
            # ACM performs managed renewal using the dedicated CA.
            invokedBy = [{ "anything-but" = "acm.amazonaws.com" }, { exists = false }]
          }
        },
        {
          eventSource       = ["acm.amazonaws.com"]
          eventName         = ["ExportCertificate"]
          requestParameters = { certificateArn = [module.api_gateway.platform_api_gateway_client_certificate_arn] }
        },
      ]
    }
  })
}

resource "aws_iam_role" "gateway_audit_alerts" {
  count = local.enable_gateway_security_alerts ? 1 : 0
  name  = "${var.regional_id}-gateway-audit-alerts"
  tags  = local.gateway_security_tags

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "sts:AssumeRole"
      Principal = { Service = "events.amazonaws.com" }
      Condition = {
        StringEquals = { "aws:SourceAccount" = data.aws_caller_identity.current.account_id }
        ArnEquals = {
          "aws:SourceArn" = [aws_cloudwatch_event_rule.gateway_admin_write[0].arn, aws_cloudwatch_event_rule.gateway_client_certificate_write[0].arn]
        }
      }
    }]
  })
}

resource "aws_iam_role_policy" "gateway_audit_alerts" {
  count = local.enable_gateway_security_alerts ? 1 : 0
  role  = aws_iam_role.gateway_audit_alerts[0].id
  name  = "gateway-audit-alerts"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = "sns:Publish"
        Resource = module.sns_alerting[0].sns_topic_arn
      },
      {
        Effect   = "Allow"
        Action   = ["kms:Decrypt", "kms:GenerateDataKey"]
        Resource = module.sns_alerting[0].kms_key_arn
      },
    ]
  })
}

resource "aws_cloudwatch_event_target" "gateway_admin_write" {
  count    = local.enable_gateway_security_alerts ? 1 : 0
  rule     = aws_cloudwatch_event_rule.gateway_admin_write[0].name
  arn      = module.sns_alerting[0].sns_topic_arn
  role_arn = aws_iam_role.gateway_audit_alerts[0].arn

  depends_on = [aws_iam_role_policy.gateway_audit_alerts]
}

resource "aws_cloudwatch_event_target" "gateway_client_certificate_write" {
  count    = local.enable_gateway_security_alerts ? 1 : 0
  rule     = aws_cloudwatch_event_rule.gateway_client_certificate_write[0].name
  arn      = module.sns_alerting[0].sns_topic_arn
  role_arn = aws_iam_role.gateway_audit_alerts[0].arn

  # Send CloudTrail record identifiers and operation metadata only.
  input_transformer {
    input_paths = {
      account   = "$.account"
      region    = "$.region"
      time      = "$.time"
      eventId   = "$.detail.eventID"
      eventName = "$.detail.eventName"
    }
    input_template = <<-JSON
      {
        "account": <account>,
        "region": <region>,
        "time": <time>,
        "eventID": <eventId>,
        "eventName": <eventName>
      }
    JSON
  }

  depends_on = [aws_iam_role_policy.gateway_audit_alerts]
}

resource "aws_cloudwatch_metric_alarm" "gateway_client_certificate_expiry" {
  count               = local.enable_gateway_security_alerts ? 1 : 0
  alarm_name          = local.gateway_certificate_alarm_name
  alarm_description   = "Platform API gateway client certificate expires in less than 14 days"
  alarm_actions       = [module.sns_alerting[0].sns_topic_arn]
  comparison_operator = "LessThanThreshold"
  threshold           = 14
  namespace           = "AWS/CertificateManager"
  metric_name         = "DaysToExpiry"
  statistic           = "Minimum"
  period              = 86400
  evaluation_periods  = 1
  treat_missing_data  = "missing"
  tags                = local.gateway_security_tags

  dimensions = {
    CertificateArn = module.api_gateway.platform_api_gateway_client_certificate_arn
  }
}
