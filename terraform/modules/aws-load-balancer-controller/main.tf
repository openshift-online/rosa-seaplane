data "aws_partition" "current" {}
data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

locals {
  common_tags = merge(
    var.tags,
    {
      function  = "cluster-infra"
      module    = "aws-load-balancer-controller"
      Component = "aws-load-balancer-controller"
      ManagedBy = "terraform"
    }
  )
}
