# Private ECR repository for Helm OCI charts. ROSAENG-76426 Vector pilot:
# bootstrap helm-pushes argocd/config/shared/vector/oci/vector-0.52.0.tgz
# here. Argo CD pulls oci://<account>.dkr.ecr.<region>.amazonaws.com/vector
# instead of inflating the community tarball from git.

locals {
  common_tags = merge(
    var.tags,
    {
      function = "helm-charts"
      module   = "helm-chart-ecr"
    }
  )
}

resource "aws_ecr_repository" "vector" {
  name                 = "vector"
  image_tag_mutability = "IMMUTABLE"
  force_delete         = var.environment == "ephemeral"

  image_scanning_configuration {
    scan_on_push = true
  }

  tags = merge(local.common_tags, {
    Name = "${var.cluster_id}-helm-vector"
  })
}

resource "aws_ecr_lifecycle_policy" "vector" {
  repository = aws_ecr_repository.vector.name

  policy = jsonencode({
    rules = [{
      rulePriority = 1
      description  = "Keep last 20 chart versions"
      selection = {
        tagStatus   = "any"
        countType   = "imageCountMoreThan"
        countNumber = 20
      }
      action = { type = "expire" }
    }]
  })
}

# Argo CD watches a Helm OCI repository secret (12h ECR token). A CronJob in
# the argocd wrapper refreshes it using this Pod Identity.
resource "aws_iam_role" "argocd_ecr_helm_login" {
  name        = "${var.cluster_id}-ecr-helm-login"
  description = "Pod Identity role to mint ECR tokens for Argo CD Helm OCI pulls"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Principal = {
        Service = "pods.eks.amazonaws.com"
      }
      Action = [
        "sts:AssumeRole",
        "sts:TagSession"
      ]
    }]
  })

  tags = merge(local.common_tags, {
    Name = "${var.cluster_id}-ecr-helm-login"
  })
}

resource "aws_iam_role_policy" "argocd_ecr_helm_login" {
  name = "${var.cluster_id}-ecr-helm-login"
  role = aws_iam_role.argocd_ecr_helm_login.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "ECRGetAuthorizationToken"
        Effect   = "Allow"
        Action   = "ecr:GetAuthorizationToken"
        Resource = "*"
      },
      {
        Sid    = "ECRPullVectorChart"
        Effect = "Allow"
        Action = [
          "ecr:BatchGetImage",
          "ecr:GetDownloadUrlForLayer",
          "ecr:BatchCheckLayerAvailability",
        ]
        Resource = aws_ecr_repository.vector.arn
      },
    ]
  })
}

resource "aws_eks_pod_identity_association" "argocd_ecr_helm_login" {
  cluster_name    = var.eks_cluster_name
  namespace       = "argocd"
  service_account = "argocd-ecr-helm-login"
  role_arn        = aws_iam_role.argocd_ecr_helm_login.arn

  tags = merge(local.common_tags, {
    Name = "${var.cluster_id}-ecr-helm-login-pod-identity"
  })
}
