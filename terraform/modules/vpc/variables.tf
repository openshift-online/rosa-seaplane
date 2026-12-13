# =============================================================================
# VPC Module Variables
# =============================================================================

variable "resource_name_base" {
  description = "Base name for all resources (e.g., regional-cluster-x8k2)"
  type        = string
}

variable "vpc_cidr" {
  description = "CIDR block for the VPC"
  type        = string
  default     = "10.0.0.0/16"

  validation {
    condition     = can(cidrhost(var.vpc_cidr, 0))
    error_message = "VPC CIDR must be a valid IPv4 CIDR block."
  }
}

variable "availability_zones" {
  description = "List of availability zones. If empty, will auto-detect first 3 AZs in the region."
  type        = list(string)
  default     = []

  validation {
    condition     = length(var.availability_zones) == 0 || length(var.availability_zones) >= 2
    error_message = "If specified, must provide at least 2 availability zones."
  }
}

variable "private_subnet_cidrs" {
  description = "CIDR blocks for private subnets"
  type        = list(string)
  default     = ["10.0.0.0/18", "10.0.64.0/18", "10.0.128.0/18"]

  validation {
    condition     = length(var.private_subnet_cidrs) >= 2
    error_message = "Must provide at least 2 private subnets for high availability."
  }

  validation {
    condition = length(var.availability_zones) > 0 ? (
      length(var.private_subnet_cidrs) <= length(var.availability_zones)
      ) : (
      length(var.private_subnet_cidrs) <= 3
    )
    error_message = "Number of private subnet CIDRs cannot exceed available availability zones."
  }
}

variable "public_subnet_cidrs" {
  description = "CIDR blocks for public subnets (used only for NAT gateway)"
  type        = list(string)
  default     = ["10.0.192.0/22", "10.0.196.0/22", "10.0.200.0/22"]

  validation {
    condition     = length(var.public_subnet_cidrs) >= 1
    error_message = "Must provide at least 1 public subnet for NAT gateway."
  }

  validation {
    condition = length(var.availability_zones) > 0 ? (
      length(var.public_subnet_cidrs) <= length(var.availability_zones)
      ) : (
      length(var.public_subnet_cidrs) <= 3
    )
    error_message = "Number of public subnet CIDRs cannot exceed available availability zones."
  }
}

variable "eks_control_plane_subnet_cidrs" {
  description = "CIDR blocks for the dedicated EKS control plane subnets (cluster network interfaces only), one per AZ. Empty places the cluster's interfaces in the private subnets."
  type        = list(string)
  default     = ["10.0.204.0/26", "10.0.204.64/26", "10.0.204.128/26"]

  validation {
    condition     = length(var.eks_control_plane_subnet_cidrs) == 0 || length(var.eks_control_plane_subnet_cidrs) >= 2
    error_message = "EKS needs control plane subnets in at least 2 availability zones."
  }

  # Each control plane subnet takes an AZ and a private route table by index
  # (aws_subnet.eks_control_plane, aws_route_table_association.eks_control_plane),
  # so there can't be more of them than there are private subnets.
  validation {
    condition     = length(var.eks_control_plane_subnet_cidrs) <= length(var.private_subnet_cidrs)
    error_message = "Number of EKS control plane subnet CIDRs cannot exceed the number of private subnet CIDRs."
  }
}

variable "endpoint_cidr" {
  description = "Secondary VPC CIDR holding the AWS interface endpoint subnets, one /26 per AZ. Sits outside vpc_cidr, which hosted control planes block on egress, so the AWS APIs stay reachable. Must not overlap vpc_cidr or hcp_slot_cidrs."
  type        = string
  default     = "10.255.0.0/24"

  # cidrnetmask errors on IPv6, so it rejects what cidrhost would accept.
  validation {
    condition     = can(cidrnetmask(var.endpoint_cidr))
    error_message = "endpoint_cidr must be a valid IPv4 CIDR block."
  }

  # Laid out like a slot: an aligned /24 of three /26s, one per AZ, fourth
  # spare. An endpoint takes one address per subnet, so 59 usable per AZ
  # leaves room for several times the services we run today.
  validation {
    condition     = tonumber(split("/", var.endpoint_cidr)[1]) >= 16 && tonumber(split("/", var.endpoint_cidr)[1]) <= 24
    error_message = "endpoint_cidr must be between /16 and /24 so it holds one /26 subnet per availability zone."
  }
}

# Ensure private and public subnet counts match
locals {
  # tflint-ignore: terraform_unused_declarations
  subnet_count_validation = length(var.private_subnet_cidrs) == length(var.public_subnet_cidrs) ? true : tobool("Private and public subnet counts must match")

  # One /26 per private subnet, so the CIDR has to hold that many. The default
  # /24 covers the usual three AZs; five need a /23 or wider. AWS rejects an
  # endpoint_cidr that overlaps the primary or a slot CIDR on its own.
  # tflint-ignore: terraform_unused_declarations
  endpoint_capacity_validation = pow(2, 26 - tonumber(split("/", var.endpoint_cidr)[1])) >= length(var.private_subnet_cidrs) ? true : tobool("endpoint_cidr is too small to hold one /26 per private subnet — widen it")
}

# =============================================================================
# Hosted control plane (HCP) slots (management clusters only)
# =============================================================================

variable "hcp_slot_count" {
  description = "Number of hosted control plane (HCP) slots: per-HCP /22 networks of three /24 subnets behind their own NACL. 0 (default) creates none."
  type        = number
  default     = 0

  validation {
    condition     = var.hcp_slot_count >= 0 && var.hcp_slot_count <= 99 && floor(var.hcp_slot_count) == var.hcp_slot_count
    error_message = "hcp_slot_count must be a whole number from 0 to 99 (slot names are two digits)."
  }
}

variable "hcp_slot_cidrs" {
  description = "Secondary VPC CIDRs that hold the hosted control plane slots, one /22 per slot, filled in order. All must have the same prefix length, between /16 and /22."
  type        = list(string)
  default     = ["10.1.0.0/16"]

  validation {
    condition     = alltrue([for c in var.hcp_slot_cidrs : can(cidrhost(c, 0)) && tonumber(split("/", c)[1]) >= 16 && tonumber(split("/", c)[1]) <= 22])
    error_message = "Each HCP slot CIDR must be a valid IPv4 CIDR between /16 and /22."
  }

  validation {
    condition     = length(distinct([for c in var.hcp_slot_cidrs : split("/", c)[1]])) <= 1
    error_message = "All HCP slot CIDRs must have the same prefix length."
  }
}

# Ensure the secondary CIDRs hold every slot.
locals {
  # tflint-ignore: terraform_unused_declarations
  slot_capacity_validation = var.hcp_slot_count <= length(var.hcp_slot_cidrs) * local.slots_per_cidr ? true : tobool("hcp_slot_cidrs don't have room for hcp_slot_count slots (one /22 each)")
}

variable "lb_subnet_cidrs" {
  description = "Optional IPv4 CIDRs for dedicated internal load balancer subnets, in availability zone order"
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for cidr in var.lb_subnet_cidrs : can(cidrnetmask(cidr))])
    error_message = "Load balancer subnet CIDRs must be valid IPv4 CIDR blocks."
  }

  validation {
    condition = length(var.lb_subnet_cidrs) == 0 || (
      length(var.lb_subnet_cidrs) >= 2 &&
      length(var.lb_subnet_cidrs) <= min(length(local.azs), length(var.private_subnet_cidrs))
    )
    error_message = "Provide at least two load balancer subnets and no more than one per private subnet and availability zone."
  }
}
