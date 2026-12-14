output "vector_repository_url" {
  description = "OCI registry host/name for the Vector Helm chart (without oci://)."
  value       = aws_ecr_repository.vector.repository_url
}

output "vector_repository_arn" {
  description = "ARN of the Vector Helm chart ECR repository."
  value       = aws_ecr_repository.vector.arn
}
