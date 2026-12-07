# Remaining helper images after ROSAENG-67991–67997

Most of the chart helpers on this card are already unused or pinned on
`main`. OpenShift operators are not installed to supply sidecars.

kube-webhook-certgen is not deployed. kube-prometheus-stack admission
webhooks use cert-manager (rosa-seaplane#1066). The digest-pin PR
(rosa-seaplane#1037) was closed as no longer required. The CRD upgrade Job
is also off, so busybox is not pulled. Dex is already on the GitOps image.
redis-ha on `main` is Valkey plus Hummingbird HAProxy, not the community
chart defaults. Grafana sidecar and curl init are disabled.

What still runs outside catalog operands is the AWS-published set (ALB,
Karpenter, sigv4-proxy) on ROSAENG-67996, and the HyperShift operator image
(product pin). No OpenShift operators are being installed for these helpers,
and startupapicheck stays disabled.

## Unused chart defaults

These still appear in upstream chart values. The Jobs and sidecars are off,
so they are not pulled.

| Image | Chart default | Why it is not pulled |
| --- | --- | --- |
| kube-webhook-certgen | `registry.k8s.io/ingress-nginx/kube-webhook-certgen:v1.5.3` | `admissionWebhooks.certManager.enabled: true` |
| busybox | `docker.io/busybox:latest` | `crds.upgradeJob.enabled: false` |
| upgrade-Job kubectl | `registry.k8s.io/kubectl` | same upgrade Job |
| Grafana k8s-sidecar / curl init | chart sidecar / download-dashboards images | sidecar and curl init disabled |
| cert-manager startupapicheck | not in `jetstack-cert-manager-rhel9` | `startupapicheck.enabled: false` (ROSAENG-67991) |

Do not re-enable the certgen patch Jobs, the CRD upgrade Job, or
startupapicheck to “use” a trusted build.

## Still running, tracked elsewhere

| Image | Where | Tracker |
| --- | --- | --- |
| ALB controller, Karpenter, sigv4-proxy | `public.ecr.aws` | ROSAENG-67996 written exceptions |
| HyperShift operator | `quay.io/acm-d/rhtap-hypershift-operator` | product pin, not a chart helper |
