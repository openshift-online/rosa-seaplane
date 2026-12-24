# AWS Load Balancer Controller Module

IAM role and EKS Pod Identity association for the [AWS Load Balancer Controller](https://kubernetes-sigs.github.io/aws-load-balancer-controller/). The Helm chart is deployed via ArgoCD from `argocd/config/regional-cluster/aws-load-balancer-controller/`.

Tag-aware IAM permissions are restricted to resources tagged
`elbv2.k8s.aws/cluster = <cluster_name>`. The expected value comes from the EKS
cluster name passed to this module.

Target registration for `TargetGroupBinding` is restricted to the explicit
`target_group_arns` list. The Regional Cluster config builds this list from the
API Gateway, RHOBS, and optional SRE target-group outputs used by its bindings.

## Usage

```hcl
module "aws_load_balancer_controller" {
  source            = "../../modules/aws-load-balancer-controller"
  cluster_name      = module.regional_cluster.cluster_name
  target_group_arns = var.target_group_arns
}
```
