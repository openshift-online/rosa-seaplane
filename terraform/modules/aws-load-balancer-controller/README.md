# AWS Load Balancer Controller Module

IAM role and EKS Pod Identity association for the [AWS Load Balancer Controller](https://kubernetes-sigs.github.io/aws-load-balancer-controller/). The Helm chart is deployed via ArgoCD from `argocd/config/regional-cluster/aws-load-balancer-controller/`.

Tag-aware IAM permissions are restricted to resources tagged
`elbv2.k8s.aws/cluster = <cluster_name>`. The expected value comes from the EKS
cluster name passed to this module.

Target registration for `TargetGroupBinding` is separately restricted to target
groups tagged `rosa-seaplane:targetgroupbinding-cluster = <cluster_name>`. The
Regional Cluster Terraform modules add this marker to target groups referenced
by its bindings, without granting those target groups the controller's broader
load-balancer mutation permissions.

## Usage

```hcl
module "aws_load_balancer_controller" {
  source       = "../../modules/aws-load-balancer-controller"
  cluster_name = module.regional_cluster.cluster_name
}
```
