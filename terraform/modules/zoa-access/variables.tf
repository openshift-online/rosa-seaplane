# =============================================================================
# ZOA Access Lambda Module Variables
# =============================================================================
# RC-only module — deploys the Access Lambda with Function URL (IAM auth)
# and a central-account-trusted invoker role for cross-account SRE access.
# =============================================================================

variable "regional_id" {
  description = "Regional identifier (e.g., us-east-1). Used as base name for RC-scoped resources."
  type        = string
}

variable "image_uri" {
  description = "ECR image URI for the ZOA Lambda container (same image as api/worker, different HANDLER_MODE)."
  type        = string
}

variable "sessions_table_name" {
  description = "Name of the DynamoDB boundary-sessions table (from module.zoa; required)."
  type        = string
}

variable "breakglass_table_name" {
  description = "DynamoDB table for ZOA break-glass requests (laptop approve/reject)."
  type        = string
}

variable "targets_ssm_prefix" {
  description = "SSM path prefix for target registration (e.g., /zoa/targets/us-east-1). Each cluster writes its own parameter under this prefix."
  type        = string
  default     = ""
}

variable "audit_table_name" {
  description = "Name of the existing DynamoDB audit table for ZOA audit trail."
  type        = string
}

variable "kms_key_arn" {
  description = "ARN of the KMS key for encrypting DynamoDB tables and Lambda logs."
  type        = string
}

variable "deployment_name" {
  description = "ZOA deployment name (e.g., us-east-1, us-east-1-eph-abc123). Written to SSM for autodiscovery."
  type        = string
}

variable "central_account_id" {
  description = "AWS account ID of the environment Central Account (pipeline/CodeBuild home account). Only principals in this account may assume the invoker role."
  type        = string

  validation {
    condition     = can(regex("^[0-9]{12}$", var.central_account_id))
    error_message = "central_account_id must be a 12-digit AWS account ID."
  }
}

variable "trusted_assumer_role_names" {
  description = <<-EOT
    Full IAM role names in the Central Account that may assume this invoker role (trust policy principals).
    Pass through from environment config; ARNs are built as arn:aws:iam::<central_account_id>:role/<name>.
  EOT
  type        = list(string)
  default     = []
}

variable "trusted_assumer_role_name_suffixes" {
  description = <<-EOT
    App-interface role name suffixes (without the central account ID prefix). App-interface creates SAML
    roles as "<central_account_id>-<suffix>"; suffixes are expanded here with var.central_account_id so
    config does not hardcode the hub account ID. Combined with trusted_assumer_role_names before trust policy.
    At least one name or suffix is required at apply; each expanded role must exist in central (IAM validates principals).
  EOT
  type        = list(string)
  default     = []
}

variable "mc_account_ids" {
  description = "AWS account IDs for management clusters (from management_clusters). Used for cross-account STS AssumeRole resource patterns."
  type        = list(string)
  default     = []
}

variable "boundary_ecs_cluster_arn" {
  description = "ARN of the RC ZOA Boundary ECS cluster. Used to scope StopTask/DescribeTasks."
  type        = string
}

variable "boundary_task_definition_arn_prefix" {
  description = "RC boundary task definition ARN without revision (from module.zoa-lambda). Scopes RunTask to the exact task definition family."
  type        = string
}

variable "session_max_duration_hours" {
  description = "Default boundary session length (hours) and maximum timeout_hours on session start. Set from regional-cluster zoa_boundary_session_max_duration_hours."
  type        = number
  default     = 4
}

variable "session_idle_timeout_seconds" {
  description = "Idle window (seconds) for MOTD on the boundary task and for the Worker idle reaper on active sessions. Set from regional_cluster.zoa_boundary_session_idle_timeout_seconds (same value as module.zoa-lambda worker SESSION_IDLE_TIMEOUT_SECONDS)."
  type        = number
  default     = 3600
}

variable "lambda_access_concurrency" {
  description = "Reserved concurrency for the Access Lambda. -1 = unreserved; >= 1 reserves capacity for session APIs under heavy TA load. 0 disables the function (do not use)."
  type        = number
  default     = 10

  validation {
    condition     = var.lambda_access_concurrency == -1 || var.lambda_access_concurrency >= 1
    error_message = "lambda_access_concurrency must be -1 (unreserved) or >= 1; 0 disables the Lambda."
  }
}

variable "boundary_ecs_exec_command" {
  description = "Interactive ecs:ExecuteCommand shell for boundary join (must match module.zoa-lambda boundary_ecs_exec_interactive_command / task env ZOA_ECS_EXEC_COMMAND)."
  type        = string
  default     = "runuser -u sre -- /bin/bash -l"
}

variable "exec_scoped_role_arn" {
  description = "RC boundary exec-scoped IAM role ARN (from module.zoa-lambda). Used as default for RC targets and EXEC_SCOPED_ROLE_ARN on the Lambda."
  type        = string
}

variable "lambda_execution_role_arn" {
  description = "ARN of the Access Lambda execution role from module.zoa-lambda (regional stack)."
  type        = string

  validation {
    condition     = can(regex("^arn:aws:iam::[0-9]{12}:role/", var.lambda_execution_role_arn))
    error_message = "lambda_execution_role_arn must be a valid IAM role ARN."
  }
}

variable "lambda_execution_role_name" {
  description = "Name of the Access Lambda execution role (same role as lambda_execution_role_arn)."
  type        = string
}

# --- ZOA approval directory (same TF_VAR / env names as module.zoa-lambda) ---

variable "zoa_approval_directory_bucket" {
  description = "Central S3 bucket for the team approval directory JSON (/infra/zoa/approval-directory/bucket)."
  type        = string
  default     = ""

  validation {
    condition = var.zoa_approval_directory_bucket == "" || (
      var.zoa_approval_directory_key != "" &&
      var.zoa_approval_directory_region != "" &&
      var.zoa_approval_root_approver_uids != ""
    )
    error_message = "When zoa_approval_directory_bucket is set, key, region, and root_approver_uids must also be set."
  }
}

variable "zoa_approval_directory_key" {
  description = "S3 object key for directory.json (/infra/zoa/approval-directory/key)."
  type        = string
  default     = ""
}

variable "zoa_approval_directory_region" {
  description = "AWS region of the central approval-directory bucket (/infra/zoa/approval-directory/region)."
  type        = string
  default     = ""
}

variable "zoa_approval_root_approver_uids" {
  description = "Comma-separated root approver UIDs (/infra/zoa/approval-directory/root_approver_uids)."
  type        = string
  default     = ""
  sensitive   = true
}

variable "tags" {
  description = "Additional tags to apply to all resources."
  type        = map(string)
  default     = {}
}
