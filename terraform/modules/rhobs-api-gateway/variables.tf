# =============================================================================
# Required Variables
# =============================================================================

variable "tags" {
  description = "Base tags to merge with module-specific tags (function, module)"
  type        = map(string)
  default     = {}
}

variable "regional_id" {
  description = "Regional cluster identifier for resource naming"
  type        = string
}

variable "vpc_id" {
  description = "VPC ID where the ALB and VPC Link will be created"
  type        = string
}

variable "private_subnet_ids" {
  description = "List of private subnet IDs for VPC Link placement"
  type        = list(string)

  validation {
    condition     = length(var.private_subnet_ids) >= 2
    error_message = "At least 2 private subnets are required for ALB high availability."
  }
}

variable "node_security_group_id" {
  description = "EKS node/pod security group ID - ALB needs to send traffic to pods via this SG"
  type        = string
}

variable "cluster_name" {
  description = "EKS cluster name - required for tagging target group with eks:eks-cluster-name tag for Auto Mode IAM permissions"
  type        = string
}

# =============================================================================
# API Gateway Configuration
# =============================================================================

variable "stage_name" {
  description = "API Gateway stage name"
  type        = string
  default     = "prod"
}

variable "metrics_enabled" {
  description = "Enable detailed CloudWatch metrics for all API methods"
  type        = bool
  default     = true
}

# =============================================================================
# Target Group Configuration
# =============================================================================

variable "thanos_receive_port" {
  description = "Thanos Receive remote-write port"
  type        = number
  default     = 19291

  validation {
    condition     = var.thanos_receive_port >= 1 && var.thanos_receive_port <= 65535
    error_message = "Thanos receive port must be between 1 and 65535."
  }
}

variable "thanos_receive_health_port" {
  description = "Thanos Receive HTTP port serving /-/ready (distinct from the remote-write port)"
  type        = number
  default     = 10902

  validation {
    condition     = var.thanos_receive_health_port >= 1 && var.thanos_receive_health_port <= 65535
    error_message = "Thanos health check port must be between 1 and 65535."
  }
}

variable "thanos_query_port" {
  description = "Thanos Query Frontend HTTP port"
  type        = number
  default     = 9090

  validation {
    condition     = var.thanos_query_port >= 1 && var.thanos_query_port <= 65535
    error_message = "Thanos query port must be between 1 and 65535."
  }
}

# =============================================================================
# Loki Target Group Configuration
# =============================================================================

variable "loki_distributor_port" {
  description = "Loki Distributor HTTP port for log push"
  type        = number
  default     = 3100

  validation {
    condition     = var.loki_distributor_port >= 1 && var.loki_distributor_port <= 65535
    error_message = "Loki distributor port must be between 1 and 65535."
  }
}

variable "loki_query_frontend_port" {
  description = "Loki Query Frontend HTTP port"
  type        = number
  default     = 3100

  validation {
    condition     = var.loki_query_frontend_port >= 1 && var.loki_query_frontend_port <= 65535
    error_message = "Loki query frontend port must be between 1 and 65535."
  }
}

variable "lb_subnet_ids" {
  description = "Dedicated internal load balancer subnets"
  type        = list(string)

  validation {
    condition     = length(var.lb_subnet_ids) >= 2
    error_message = "At least two dedicated load balancer subnets are required."
  }
}

variable "enable_ingress_hardening" {
  description = "Terminate HTTPS at the RHOBS ALB and restrict write routes to management cluster roles"
  type        = bool
  default     = false
}

variable "backend_certificate_arn" {
  description = "Publicly trusted ACM certificate for the RHOBS ALB"
  type        = string
  default     = null

  validation {
    condition     = !var.enable_ingress_hardening || var.backend_certificate_arn != null
    error_message = "RHOBS ingress hardening requires an ACM certificate."
  }
}

variable "backend_server_name" {
  description = "DNS name on the RHOBS backend certificate"
  type        = string
  default     = null

  validation {
    condition     = !var.enable_ingress_hardening || var.backend_server_name != null
    error_message = "RHOBS ingress hardening requires a backend certificate DNS name."
  }
}

variable "management_cluster_roles" {
  description = "Management cluster role ARNs for the respective RHOBS ingestion routes"
  type = object({
    prometheus = list(string)
    loki       = list(string)
  })
  default = {
    prometheus = []
    loki       = []
  }

  validation {
    condition = !var.enable_ingress_hardening || (
      length(var.management_cluster_roles.prometheus) > 0 &&
      length(var.management_cluster_roles.loki) > 0
    )
    error_message = "RHOBS ingress hardening requires known Prometheus and Loki role ARNs."
  }
}
