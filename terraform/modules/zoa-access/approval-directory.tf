locals {
  approval_directory_central_bucket_region = "us-east-1"
  approval_directory_product_prefix        = "rosa-seaplane"
  approval_directory_enabled = (
    var.zoa_approval_directory_central_account_id != "" &&
    var.zoa_approval_root_approver_uids != ""
  )
  approval_directory_bucket = local.approval_directory_enabled ? format(
    "%s-zoa-approval-directory-%s-%s-an",
    local.approval_directory_product_prefix,
    var.zoa_approval_directory_central_account_id,
    local.approval_directory_central_bucket_region,
  ) : ""
  approval_directory_key = "directory.json"

  approval_directory_env = local.approval_directory_enabled ? {
    ZOA_APPROVAL_DIRECTORY_BUCKET   = local.approval_directory_bucket
    ZOA_APPROVAL_DIRECTORY_KEY      = local.approval_directory_key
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
      Resource = "arn:aws:s3:::${local.approval_directory_bucket}/${local.approval_directory_key}"
    }]
  })
}