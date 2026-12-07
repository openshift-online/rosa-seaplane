# Remaining helper images

Most of the chart helpers on this card are already unused or pinned on
`main`. OpenShift operators are not installed to supply sidecars.

## Unused chart defaults

These still appear in upstream chart values. The Jobs and sidecars are off,
so they are not pulled.

| Image                           | Chart default                                               | Why it is not pulled                          |
| ------------------------------- | ----------------------------------------------------------- | --------------------------------------------- |
| kube-webhook-certgen            | `registry.k8s.io/ingress-nginx/kube-webhook-certgen:v1.5.3` | `admissionWebhooks.certManager.enabled: true` |
| busybox                         | `docker.io/busybox:latest`                                  | `crds.upgradeJob.enabled: false`              |
| upgrade-Job kubectl             | `registry.k8s.io/kubectl`                                   | same upgrade Job                              |
| Grafana k8s-sidecar / curl init | chart sidecar / download-dashboards images                  | sidecar and curl init disabled                |
| cert-manager startupapicheck    | not in `jetstack-cert-manager-rhel9`                        | `startupapicheck.enabled: false`              |

Do not re-enable the certgen patch Jobs, the CRD upgrade Job, or
startupapicheck to “use” a trusted build.
