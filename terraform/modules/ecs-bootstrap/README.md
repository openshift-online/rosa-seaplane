# ECS Bootstrap Module

This Terraform module creates an ECS Fargate infrastructure for external ArgoCD bootstrap execution. It provides access to secure, auditable tasks to run against the regional/management AWS accounts and EKS cluster.

## Overview

The module creates:

- **ECS Fargate Cluster**: Dedicated cluster for bootstrap operations
- **ECS Task Definition**: Containerized bootstrap execution with AWS CLI base image
- **IAM Roles**: Separate execution and task roles with minimal required permissions
- **Security Groups**: Network isolation with controlled EKS API access
- **CloudWatch Logging**: Complete audit trail for all bootstrap operations

## Usage

```hcl
module "ecs_bootstrap" {
  source = "../../../modules/ecs-bootstrap"

  vpc_id                        = module.eks_cluster.vpc_id
  private_subnets              = module.eks_cluster.private_subnets
  eks_cluster_arn              = module.eks_cluster.cluster_arn
  eks_cluster_name             = module.eks_cluster.cluster_name
  eks_cluster_security_group_id = module.eks_cluster.cluster_security_group_id
  cluster_id                   = var.regional_id  # or var.management_id

  # Karpenter auth is handled by Pod Identity (in eks-cluster module)
}
```

## Bootstrap Sequence

The ECS task executes the following steps in order:

1. **Clone repository**: Checks out the configured git branch
2. **Push Vector Helm OCI**: `helm push`es `argocd/config/shared/vector/oci/vector-0.52.0.tgz` to the account ECR (skips if the immutable tag exists)
3. **Configure kubectl**: Updates kubeconfig for the private EKS cluster
4. **Wait for addons**: Polls until CoreDNS and metrics-server are Active on the `karpenter-bootstrap` node group
5. **Seed Helm OCI secret**: writes `helm-ecr` so Argo CD can pull charts from ECR
6. **Install ArgoCD**: Installs ArgoCD via Helm and creates the Application of Applications for GitOps self-management

After ECS bootstrap completes, ArgoCD takes over cluster management:

1. **Install Karpenter**: ArgoCD deploys the `karpenter` Application, installing Karpenter via Helm
2. **Create eks-nodepool Application**: ArgoCD deploys the `eks-nodepool` Application, which applies the `EC2NodeClass` and cluster-type-specific workloads `NodePool`

**Note**: The `workloads` `EC2NodeClass` uses the AMI pinned by `worker_node_ami` in `config/defaults.yaml` (a custom RHEL-based AMI, `amiFamily: AL2023`), which is set for every environment today. Only when `worker_node_ami` is null does it fall back to Bottlerocket FIPS AMIs selected via name filter (`bottlerocket-aws-k8s-1.34-fips-x86_64-*`), since Karpenter's alias system [does not support FIPS variants](https://github.com/aws/karpenter-provider-aws/issues/8198).

## Security Features

### Network Security

- **Private Execution**: Tasks run in private subnets without public IPs
- **Controlled Access**: Security groups allow only necessary EKS API access (port 443)

### IAM Security

- **EKS Access Entries**: Uses EKS access entry mechanism for Kubernetes RBAC
- **Minimal Permissions**: Task role has only required EKS, SSM, and Helm/kubectl permissions

### Audit Trail

- **CloudWatch Logs**: Complete logging of all bootstrap operations including Karpenter prewarm diagnostics
- **ECS Task Tracking**: Task execution history and status
- **Infrastructure as Code**: All permissions and configuration defined in Terraform

## Inputs

| Name                            | Description                                                       | Type           | Default | Required |
| ------------------------------- | ----------------------------------------------------------------- | -------------- | ------- | :------: |
| `cluster_id`                    | Cluster identifier for resource naming (e.g., `regional`, `mc01`) | `string`       | n/a     |   yes    |
| `vpc_id`                        | VPC ID for ECS task execution                                     | `string`       | n/a     |   yes    |
| `private_subnets`               | Private subnet IDs for task execution                             | `list(string)` | n/a     |   yes    |
| `eks_cluster_arn`               | EKS cluster ARN for bootstrap configuration                       | `string`       | n/a     |   yes    |
| `eks_cluster_name`              | EKS cluster name for bootstrap configuration                      | `string`       | n/a     |   yes    |
| `eks_cluster_security_group_id` | EKS cluster security group ID                                     | `string`       | n/a     |   yes    |
| `environment`                   | Environment name for tagging                                      | `string`       | `"dev"` |    no    |

## Outputs

| Name                          | Description                                            |
| ----------------------------- | ------------------------------------------------------ |
| `ecs_cluster_arn`             | ARN of the ECS cluster for bootstrap tasks             |
| `task_definition_arn`         | ARN of the ECS task definition for bootstrap execution |
| `log_group_name`              | CloudWatch log group name for bootstrap operations     |
| `bootstrap_security_group_id` | Security group ID for bootstrap ECS tasks              |
| `private_subnets`             | Private subnet IDs where bootstrap tasks run           |

## Requirements

| Name      | Version   |
| --------- | --------- |
| terraform | >= 1.14.3 |
| aws       | >= 5.0    |
