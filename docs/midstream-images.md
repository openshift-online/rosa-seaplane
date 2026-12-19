# Midstream images

Inventory after the HyperFleet image pins. Pin how-tos (why this tag, command
patches, bootstrap) stay on their own pages. This file is the written
exceptions and leftover helpers.

| Document                                                         | Topic                                             |
| ---------------------------------------------------------------- | ------------------------------------------------- |
| [Loki and Grafana Red Hat images](loki-grafana-redhat-images.md) | ROSAENG-67993 operand pin                         |
| [Argo CD Red Hat images](argocd-redhat-images.md)                | ROSAENG-67992 GitOps 1.22 pin on argo-helm 10.9.6 |

## AWS-built exceptions (ROSAENG-67996)

Type 3 images HyperFleet already runs on EKS that have **no** usable
`registry.redhat.io` equivalent. These stay on AWS-published `public.ecr.aws`
sources until a catalog image exists or a Konflux rebuild is explicitly taken
up. This is not a pin.

Review by **2027-03-03** (or earlier if a Red Hat catalog image ships).

| Image                                                     | Current chart / deploy                                                                                                                                                   | Reason                                                                                    | Expiry     |
| --------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | ----------------------------------------------------------------------------------------- | ---------- |
| `public.ecr.aws/eks/aws-load-balancer-controller:v2.17.1` | Helm [aws-load-balancer-controller 1.17.1](https://aws.github.io/eks-charts) (`argocd/config/regional-cluster/aws-load-balancer-controller`)                             | AWS-built; bootstrap-critical; no RH catalog image. Chart held at 1.17.1 (ROSAENG-75299). | 2027-03-03 |
| `public.ecr.aws/karpenter/controller:1.15.1`              | Helm OCI `oci://public.ecr.aws/karpenter` 1.15.1 (`argocd/config/shared/karpenter`)                                                                                      | AWS-built; bootstrap-critical; no RH catalog image.                                       | 2027-03-03 |
| `public.ecr.aws/aws-observability/aws-sigv4-proxy:1.13`   | MC metrics `argocd/config/management-cluster/monitoring/templates/sigv4-proxy-deployment.yaml`; Vector logs `argocd/config/shared/vector/values-management-cluster.yaml` | AWS-built; no RH catalog image. Both call sites use 1.13.                                 | 2027-03-03 |

## Remaining unused chart defaults (ROSAENG-67997)

These still appear in upstream chart values. The Jobs and sidecars are off, so
they are not pulled. OpenShift operators are not installed to supply sidecars.

| Image                           | Chart default                                                             | Why it is not pulled                          |
| ------------------------------- | ------------------------------------------------------------------------- | --------------------------------------------- |
| kube-webhook-certgen            | `registry.k8s.io/ingress-nginx/kube-webhook-certgen:v1.5.3`               | `admissionWebhooks.certManager.enabled: true` |
| busybox                         | `docker.io/busybox:latest`                                                | `crds.upgradeJob.enabled: false`              |
| upgrade-Job kubectl             | `registry.k8s.io/kubectl`                                                 | same upgrade Job                              |
| Grafana k8s-sidecar / curl init | `quay.io/kiwigrid/k8s-sidecar:1.28.0`, `docker.io/curlimages/curl:7.85.0` | sidecar and curl init disabled                |
| cert-manager startupapicheck    | `quay.io/jetstack/cert-manager-startupapicheck:v1.19.6`                   | `startupapicheck.enabled: false`              |

Do not re-enable the certgen patch Jobs, the CRD upgrade Job, or
startupapicheck to “use” a trusted build.

`make check-image-compliance` (unit-tests) helm-templates the GitOps wrapper
charts with `--skip-tests` and fails if a rendered image is not a Red Hat /
first-party registry and is not listed in
[`ci/image-exceptions.yaml`](../ci/image-exceptions.yaml). E2e dumps RC/MC
pod images after the suites and classifies that dump with the same file, so
an operator-pulled image that GitOps never rendered still fails the job.
First-party includes `rosa-seaplane-*` on any 12-digit account ECR (the
image-registry account, not only RC/MC). ThanosReceive does not enable
`kube-resource-sync` (no catalog image for that sidecar). ThanosRuler's
config-reloader is `CONFIG_RELOADER_IMAGE` on the operator, pinned to the
same `ose-prometheus-config-reloader-rhel9` as kube-prometheus-stack.
Re-enabling an unused helper, or adding any other non-compliant image, fails
the unit-test check.
