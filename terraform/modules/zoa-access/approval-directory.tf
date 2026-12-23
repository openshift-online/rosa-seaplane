# Central approval directory (pipeline SSM handoff). Same env names and IAM pattern as module.zoa-lambda.
# See rosa-seaplane-internal modules/zoa-approval-directory and docs/design/zoa-architecture.md.

locals {
  approval_directory_enabled = (
    var.zoa_approval_directory_bucket != "" &&
    var.zoa_approval_directory_key != "" &&
    var.zoa_approval_directory_region != "" &&
    var.zoa_approval_root_approver_uids != ""
  )

  approval_directory_env = local.approval_directory_enabled ? {
    ZOA_APPROVAL_DIRECTORY_BUCKET   = var.zoa_approval_directory_bucket
    ZOA_APPROVAL_DIRECTORY_KEY      = var.zoa_approval_directory_key
    ZOA_APPROVAL_DIRECTORY_REGION   = var.zoa_approval_directory_region
    ZOA_APPROVAL_ROOT_APPROVER_UIDS = var.zoa_approval_root_approver_uids
  } : {}
}

resource "aws_iam_role_policy" "lambda_approval_directory_s3" {
  count = local.approval_directory_enabled ? 1 : 0

  name = "${var.regional_id}-zoa-access-approval-directory-s3"
  role = var.lambda_execution_role_name

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Action = [
        "s3:GetObject",
        "s3:GetObjectVersion",
      ]
      Resource = "arn:aws:s3:::${var.zoa_approval_directory_bucket}/${var.zoa_approval_directory_key}"
    }]
  })
}