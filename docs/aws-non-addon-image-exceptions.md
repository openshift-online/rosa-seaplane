# AWS non-add-on image exceptions (ROSAENG-67996)

Type 3 images HyperFleet already runs on EKS that have **no** usable
`registry.redhat.io` equivalent. These stay on AWS-published
`public.ecr.aws` sources until a catalog image exists or a Konflux rebuild
is explicitly taken up. This is not a pin.

Inventory classification:
[image-compliance sheet](https://docs.google.com/spreadsheets/d/1VpxD9tj8Rv1llYtcjE6sSiwFmYeG4PmjrYajkHUezgg/edit?gid=0#gid=0).

Owner is the ROSA Seaplane team. Review by **2027-03-03** (or earlier if a
Red Hat catalog image ships).

| Image                                                     | Current chart / deploy                                                                                                                       | Reason                                                                                         | Expiry     |
| --------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------- | ---------- |
| `public.ecr.aws/eks/aws-load-balancer-controller:v2.17.1` | Helm [aws-load-balancer-controller 1.17.1](https://aws.github.io/eks-charts) (`argocd/config/regional-cluster/aws-load-balancer-controller`) | AWS-built; bootstrap-critical; no RH catalog image. Chart held at 1.17.1 (ROSAENG-75299).      | 2027-03-03 |
| `public.ecr.aws/karpenter/controller:1.15.1`              | Helm OCI `oci://public.ecr.aws/karpenter` 1.15.1 (`argocd/config/shared/karpenter`)                                                          | AWS-built; bootstrap-critical; no RH catalog image. Git is 1.15.1, not 1.14.0.                 | 2027-03-03 |
| `public.ecr.aws/aws-observability/aws-sigv4-proxy:1.11`   | Custom Deployment `argocd/config/management-cluster/monitoring/templates/sigv4-proxy-deployment.yaml`                                        | AWS-built; no RH catalog image.                                                                | 2027-03-03 |
| `public.ecr.aws/aws-observability/aws-sigv4-proxy:1.13`   | Vector logs `argocd/config/shared/vector/values-management-cluster.yaml`                                                                     | AWS-built; no RH catalog image. Same image family as MC monitoring sigv4-proxy, different tag. | 2027-03-03 |

Not in this list:

- Regional-cluster cloudwatch-exporter (YACE) — not AWS-built; pin the existing
  rhobs-yace image (same digest as management cluster).
- Envoy — no standalone GitOps chart found; do not except or rebuild until the
  inventory row is mapped to a deploy path.
