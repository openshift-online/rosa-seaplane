data "aws_partition" "current" {}

data "aws_acmpca_certificate_authority" "gateway_client" {
  count = var.enable_mtls ? 1 : 0
  arn   = var.client_ca_arn
}

locals {
  # A DNS name AWS already accepts for the REST API supplies the backend Host
  # header and certificate name. VPC Link still connects to backend_arn.
  backend_server_name     = coalesce(var.api_domain_name, "${aws_api_gateway_rest_api.main.id}.execute-api.${data.aws_region.current.region}.${data.aws_partition.current.dns_suffix}")
  client_certificate_name = "api-gateway.${var.regional_id}.seaplane.internal"
  client_ca_pem           = var.enable_mtls ? "${trimspace(data.aws_acmpca_certificate_authority.gateway_client[0].certificate)}\n" : ""
  backend_arn             = var.enable_mtls ? aws_lb.platform_nlb[0].arn : aws_lb.platform[0].arn
  backend_uri             = var.enable_mtls ? "https://${local.backend_server_name}:443" : "http://${aws_lb.platform[0].dns_name}"
}

resource "aws_acm_certificate" "gateway_client" {
  count                     = var.enable_mtls ? 1 : 0
  certificate_authority_arn = var.client_ca_arn
  domain_name               = local.client_certificate_name
  key_algorithm             = "RSA_2048"

  options {
    export = "DISABLED"
  }

  lifecycle {
    create_before_destroy = true
  }

  tags = merge(local.common_tags, {
    Name = "${var.regional_id}-api-gateway-client"
  })
}

resource "aws_security_group" "nlb" {
  count       = var.enable_mtls ? 1 : 0
  name        = "${var.regional_id}-api-nlb"
  description = "Security group for internal Platform API NLB"
  vpc_id      = var.vpc_id

  tags = merge(local.common_tags, {
    Name = "${var.regional_id}-api-nlb"
  })
}

resource "aws_vpc_security_group_egress_rule" "vpc_link_to_nlb" {
  count                        = var.enable_mtls ? 1 : 0
  security_group_id            = aws_security_group.vpc_link.id
  description                  = "Allow TLS to Platform API NLB"
  ip_protocol                  = "tcp"
  from_port                    = 443
  to_port                      = 443
  referenced_security_group_id = aws_security_group.nlb[0].id
  tags                         = local.common_tags
}

resource "aws_vpc_security_group_ingress_rule" "nlb_from_vpc_link" {
  count                        = var.enable_mtls ? 1 : 0
  security_group_id            = aws_security_group.nlb[0].id
  description                  = "Allow TLS from the Platform API VPC Link"
  ip_protocol                  = "tcp"
  from_port                    = 443
  to_port                      = 443
  referenced_security_group_id = aws_security_group.vpc_link.id
  tags                         = local.common_tags
}

locals {
  nlb_target_ports = { tls = 8443, health = 8081 }
}

resource "aws_vpc_security_group_egress_rule" "nlb_to_targets" {
  for_each                     = var.enable_mtls ? local.nlb_target_ports : {}
  security_group_id            = aws_security_group.nlb[0].id
  description                  = "Allow NLB ${each.key} traffic to Platform API pods"
  ip_protocol                  = "tcp"
  from_port                    = each.value
  to_port                      = each.value
  referenced_security_group_id = var.node_security_group_id
  tags                         = local.common_tags
}

resource "aws_vpc_security_group_ingress_rule" "nodes_from_nlb" {
  for_each                     = var.enable_mtls ? local.nlb_target_ports : {}
  security_group_id            = var.node_security_group_id
  description                  = "Allow NLB ${each.key} traffic to Platform API pods"
  ip_protocol                  = "tcp"
  from_port                    = each.value
  to_port                      = each.value
  referenced_security_group_id = aws_security_group.nlb[0].id
  tags                         = local.common_tags
}

resource "aws_lb" "platform_nlb" {
  count                            = var.enable_mtls ? 1 : 0
  name                             = "${var.regional_id}-api-nlb"
  internal                         = true
  load_balancer_type               = "network"
  security_groups                  = [aws_security_group.nlb[0].id]
  subnets                          = var.lb_subnet_ids
  enable_cross_zone_load_balancing = true

  tags = merge(local.common_tags, {
    Name = "${var.regional_id}-api-nlb"
  })
}

resource "aws_lb_target_group" "platform_nlb" {
  count              = var.enable_mtls ? 1 : 0
  name               = "${var.regional_id}-api-nlb"
  port               = local.nlb_target_ports.tls
  protocol           = "TCP"
  vpc_id             = var.vpc_id
  target_type        = "ip"
  preserve_client_ip = "false"

  health_check {
    enabled             = true
    path                = "/readyz"
    port                = tostring(local.nlb_target_ports.health)
    protocol            = "HTTP"
    healthy_threshold   = 2
    unhealthy_threshold = 3
    timeout             = var.health_check_timeout
    interval            = var.health_check_interval
    matcher             = "200"
  }

  tags = merge(local.common_tags, {
    Name                   = "${var.regional_id}-api-nlb"
    "eks:eks-cluster-name" = var.cluster_name
  })
}

resource "aws_lb_listener" "platform_nlb" {
  count             = var.enable_mtls ? 1 : 0
  load_balancer_arn = aws_lb.platform_nlb[0].arn
  port              = 443
  protocol          = "TCP"
  tags              = local.common_tags

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.platform_nlb[0].arn
  }
}
