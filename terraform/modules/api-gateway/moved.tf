moved {
  from = aws_lb.platform
  to   = aws_lb.platform[0]
}

moved {
  from = aws_lb_target_group.platform
  to   = aws_lb_target_group.platform[0]
}

moved {
  from = aws_lb_listener.platform
  to   = aws_lb_listener.platform[0]
}

moved {
  from = aws_security_group.alb
  to   = aws_security_group.alb[0]
}

moved {
  from = aws_vpc_security_group_egress_rule.vpc_link_to_alb
  to   = aws_vpc_security_group_egress_rule.vpc_link_to_alb[0]
}

moved {
  from = aws_vpc_security_group_ingress_rule.alb_from_vpc_link
  to   = aws_vpc_security_group_ingress_rule.alb_from_vpc_link[0]
}

moved {
  from = aws_vpc_security_group_egress_rule.alb_to_targets
  to   = aws_vpc_security_group_egress_rule.alb_to_targets[0]
}

moved {
  from = aws_vpc_security_group_ingress_rule.nodes_from_alb
  to   = aws_vpc_security_group_ingress_rule.nodes_from_alb[0]
}
