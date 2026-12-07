# Remaining helper images

This page inventories remaining chart helper images after the midstream
image pins. Most are unused or pinned on `main`. OpenShift operators
are not installed to supply sidecars.

## Unused chart defaults

These still appear in upstream chart values. The Jobs and sidecars are off,
so they are not pulled.

| Image                           | Chart default                                                             | Why it is not pulled                          |
| ------------------------------- | ------------------------------------------------------------------------- | --------------------------------------------- |
| kube-webhook-certgen            | `registry.k8s.io/ingress-nginx/kube-webhook-certgen:v1.5.3`               | `admissionWebhooks.certManager.enabled: true` |
| busybox                         | `docker.io/busybox:latest`                                                | `crds.upgradeJob.enabled: false`              |
| upgrade-Job kubectl             | `registry.k8s.io/kubectl`                                                 | same upgrade Job                              |
| Grafana k8s-sidecar / curl init | `quay.io/kiwigrid/k8s-sidecar:1.28.0`, `docker.io/curlimages/curl:7.85.0` | sidecar and curl init disabled                |
| cert-manager startupapicheck    | `quay.io/jetstack/cert-manager-startupapicheck:v1.19.6`                   | `startupapicheck.enabled: false`              |

Do not re-enable the certgen patch Jobs, the CRD upgrade Job, or
startupapicheck to “use” a trusted build.
