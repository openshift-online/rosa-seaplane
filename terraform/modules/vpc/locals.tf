locals {
  azs = length(var.availability_zones) > 0 ? var.availability_zones : slice(data.aws_availability_zones.available.names, 0, 3)

  # One /26 per routed AZ, carved from the secondary endpoint CIDR. Matched to
  # the private subnets so every AZ with NAT egress has a local endpoint.
  endpoint_subnet_cidrs = [
    for i in range(length(var.private_subnet_cidrs)) :
    cidrsubnet(var.endpoint_cidr, 26 - tonumber(split("/", var.endpoint_cidr)[1]), i)
  ]

  common_tags = {
    function  = "cluster-infra"
    module    = "vpc"
    ManagedBy = "terraform"
  }
}
