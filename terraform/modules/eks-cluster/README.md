# EKS Cluster Module

Creates private EKS clusters with security-first configuration and standardized naming/tagging.

## Features

- **Deterministic Resource Naming**: Uses `cluster_id` for all resource names (e.g., `regional`, `mc01`)
- **Provider-Level Tagging**: Enforces required organizational tags via AWS provider default_tags
- **Fully Private Clusters**: EKS control plane with private endpoint only
- **Self-managed Karpenter**: Node provisioning via Karpenter v1 with custom EC2NodeClass
- **GitOps Bootstrap**: Automated ArgoCD installation via ECS Fargate task for self-management
- **Security Hardening**: KMS encryption, IMDSv2 enforcement, and network segmentation
- **High Availability**: Multi-AZ NAT Gateways for fault-tolerant egress connectivity

## Security & Scalability Enhancements

### Network Security

- **KMS Encryption**: Kubernetes secrets encrypted at rest using customer-managed keys
- **Dedicated Security Groups**: VPC endpoints use isolated security groups (port 443 from VPC CIDR only)
- **Restricted Egress**: Cluster egress limited to HTTPS for container registries and VPC internal traffic
- **EKS Authentication**: Configured for API_AND_CONFIG_MAP mode

### High Availability Network Architecture

- **Multi-AZ NAT Deployment**: One NAT Gateway per availability zone eliminates single points of failure
- **Per-AZ Route Tables**: Traffic distribution across availability zones for fault isolation
- **Improved Resilience**: AZ outages don't impact other zones' external connectivity

## Naming Convention

All resources are named using the `cluster_id` variable passed to the module (e.g., `regional`, `mc01`, or `xg4y-regional` in CI).

**Examples:**

- EKS Cluster: `mc01`
- VPC: `mc01-vpc`
- IAM Roles: `mc01-cluster-role`
- KMS Alias: `alias/mc01-eks-secrets`

Resource names are deterministic — no random suffixes. An optional CI prefix (e.g., `xg4y-`) provides isolation when multiple clusters share the same AWS account. Environment is applied as a tag, not embedded in resource names.

## Required Provider Configuration

**IMPORTANT**: You must configure the required tags in your AWS provider's `default_tags`:

```hcl
provider "aws" {
  region = "eu-west-1"

  default_tags {
    tags = {
      app-code      = "APP001"        # CMDB Application ID (required)
      service-name  = "rosa-seaplane" # Service name for resource attribution (required)
      service-phase = "development"   # development, staging, or production (required)
      cost-center   = "123"          # 3-digit cost center code (required)
      environment   = "development"  # Environment name (required)
    }
  }
}
```

## Usage

### Management Cluster

```hcl
module "management_cluster" {
  source = "./terraform/modules/eks-cluster"

  cluster_id   = var.management_id

  # Optional cluster configuration
  cluster_version = "1.37"
}
```

### Regional Cluster

```hcl
module "regional_cluster" {
  source = "./terraform/modules/eks-cluster"

  cluster_id   = var.regional_id

}
```

## Variables

| Name                          | Description                                                                     | Type           | Default                                               | Required |
| ----------------------------- | ------------------------------------------------------------------------------- | -------------- | ----------------------------------------------------- | -------- |
| `cluster_id`                  | Deterministic cluster identifier for resource naming (e.g., `regional`, `mc01`) | `string`       | n/a                                                   | yes      |
| `cluster_version`             | Kubernetes version                                                              | `string`       | `"1.37"`                                              | no       |
| `availability_zones`          | List of availability zones (auto-detected if empty)                             | `list(string)` | `[]`                                                  | no       |
| `private_subnet_cidrs`        | CIDR blocks for private subnets                                                 | `list(string)` | `["10.0.0.0/18", "10.0.64.0/18", "10.0.128.0/18"]`    | no       |
| `public_subnet_cidrs`         | CIDR blocks for public subnets                                                  | `list(string)` | `["10.0.192.0/22", "10.0.196.0/22", "10.0.200.0/22"]` | no       |
| `ami_kms_key_arn`             | KMS key ARN for FIPS AMI EBS snapshots (grants Karpenter controller access)     | `string`       | `""`                                                  | no       |
| `bootstrap_enabled`           | Enable ArgoCD bootstrap for GitOps management                                   | `bool`         | `true`                                                | no       |
| `argocd_namespace`            | Kubernetes namespace for ArgoCD installation                                    | `string`       | `"argocd"`                                            | no       |
| `argocd_chart_version`        | ArgoCD Helm chart version                                                       | `string`       | `"9.3.0"`                                             | no       |
| `bootstrap_repository_url`    | Git repository URL for ArgoCD configuration                                     | `string`       | `"https://github.com/openshift-online/rosa-seaplane"` | no       |
| `bootstrap_repository_branch` | Git branch to track                                                             | `string`       | `"main"`                                              | no       |

## Outputs

| Name                                   | Description                                        |
| -------------------------------------- | -------------------------------------------------- |
| `cluster_name`                         | EKS cluster name (same as `cluster_id`)            |
| `cluster_endpoint`                     | EKS cluster API endpoint                           |
| `cluster_certificate_authority_data`   | Base64 encoded certificate data                    |
| `vpc_id`                               | VPC ID where cluster is deployed                   |
| `private_subnets`                      | Private subnet IDs where worker nodes are deployed |
| `cluster_security_group_id`            | EKS cluster security group ID                      |
| `karpenter_queue_url`                  | SQS queue URL for Karpenter interruption handling  |
| `karpenter_node_instance_profile_name` | Instance profile for Karpenter-provisioned nodes   |
| `bootstrap_report`                     | Bootstrap process information and status           |

## Bootstrap Functionality

When `bootstrap_enabled` is `true`, the module automatically installs ArgoCD for GitOps management:

1. **ECS Fargate Task**: Executes within cluster VPC for secure bootstrap operations
2. **Tool Installation**: Downloads kubectl, helm, and AWS CLI at runtime
3. **Addon Wait**: Waits for CoreDNS, metrics-server, and Pod Identity agent to become Active
4. **ArgoCD Installation**: Installs ArgoCD via Helm with cluster-only access
5. **GitOps Configuration**: Creates Application of Applications for self-management
6. **Synchronous Execution**: Bootstrap completes during `terraform apply` with visible logs

### Bootstrap Process

The ECS bootstrap task:

- Runs in the cluster's private subnets for network access
- Updates kubeconfig using EKS access entries
- Waits for CoreDNS, metrics-server, and Pod Identity agent to become Active
- Installs ArgoCD using Helm from the official repository
- Creates bootstrap application pointing to your repository
- Enables ArgoCD to take over cluster management

- **`karpenter-bootstrap` managed node group**: 2x AL2023 m7i.xlarge nodes. ArgoCD and Karpenter schedule here via the `system-cluster-critical` PriorityClass (able to preempt lower-priority pods rather than excluding them via a taint). Hosts Karpenter controller, CoreDNS, and metrics-server.
- **Karpenter controller IAM role**: Pod Identity-backed, scoped to `karpenter/karpenter` ServiceAccount with SQS, EC2, and IAM instance profile permissions.
- **Karpenter node IAM role**: Full `AmazonEKSWorkerNodePolicy`, VPC CNI, ECR pull-only, and optional KMS decrypt for FIPS AMI snapshots.
- **SQS queue**: Receives EC2 interruption events (spot reclamation, instance health, rebalance) for graceful node draining.
- **EventBridge rules**: Four rules forward EC2 lifecycle events to the SQS queue.

For the node provisioning strategy, including why Auto Mode was replaced with self-managed Karpenter, see [FIPS-Only EKS Compute](../../../docs/design/fips-eks-compute.md). For Karpenter IAM role design, see [Karpenter Node Provisioning](../../../docs/design/karpenter-node-provisioning.md). FIPS-validated compute will be delivered as part of the RHEL AMI work.

## Requirements

- Terraform >= 1.14.3
- AWS Provider >= 6.0
- Required provider `default_tags` configuration
