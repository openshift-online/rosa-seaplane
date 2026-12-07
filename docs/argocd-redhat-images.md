# Argo CD Red Hat image pins (ROSAENG-67992)

OpenShift GitOps does not publish a Helm chart that can run on EKS (operator + CR, OLM). The wrapper stays [argo-helm](https://argoproj.github.io/argo-helm) `argo-cd`, held at **10.9.6** (`appVersion` **v3.5.3**) so it matches GitOps **1.22** (Argo CD **3.5.3**, Dex **2.45.1**). The GitOps operator and `redhat-cop/gitops-operator` are not installed on EKS.

Chart **10.11.6** is Argo CD **v3.5.6**. That is not a tag swap onto GitOps 1.22. Do not bump the wrapper past 10.9.6 until a GitOps `argocd-rhel9` tag is that chart’s `appVersion`.

## Pin

| Image   | Repository                                           | Tag / digest                                                                             |
| ------- | ---------------------------------------------------- | ---------------------------------------------------------------------------------------- |
| Argo CD | `registry.redhat.io/openshift-gitops-1/argocd-rhel9` | `v1.22.3@sha256:a4492e603ffa70327ac27094723819e55f2b2b038338eea8eac2e7c2f425a420`        |
| Dex     | `registry.redhat.io/openshift-gitops-1/dex-rhel9`    | `v1.22.3@sha256:a6d9927bb83c40da1e1ddec30ac41e15c9c4ea98228d05e57468a4d5bd590d1b`        |
| Valkey  | `registry.redhat.io/rhel9/valkey-8`                  | `9.9-1795268622@sha256:2a68e216f6d9afd5e0fdefda48129dc779e0caadddef9c443e8fa51edfde747d` |
| HAProxy | `registry.access.redhat.com/hi/haproxy`              | `3.0.32@sha256:c250f0dd8ba33cd290c4369ea0bd8e6383195653ed8720ab7d7b7c897aaab975`         |

The Argo CD wrapper bundles `redis-ha` **4.38.0**. Its Valkey and HAProxy image
overrides are in `argocd/config/shared/argocd/values.yaml`. The Redis and
Sentinel containers invoke `valkey-server` and `valkey-sentinel`. The subchart's
generated init and health scripts call `redis-cli`, so a pod-shared symlink to
Valkey's `valkey-cli` is created at startup and added to PATH. The HAProxy
image's built-in entrypoint and default command are used. The shared
Kustomize/Helm post-render patch selects the shell-capable Valkey image for
HAProxy's `config-init` helper; the main HAProxy image itself has no shell.

This Argo CD deployment is part of ROSA Seaplane but is bootstrapped on EKS,
not inside an OpenShift/ROSA cluster. It cannot rely on the `restricted-v2` SCC
to assign volume groups, so Redis and HAProxy use `fsGroup: 1001` for their
writable `emptyDir` mounts. Valkey leaves `runAsUser` unset to use its numeric
image user; HAProxy sets `runAsUser: 999` because its image declares the user
by name, which EKS cannot validate with `runAsNonRoot: true`. If these pods are
ever moved onto OpenShift, use a separate values overlay that delegates
`runAsUser` and `fsGroup` to the SCC.

`argo-helm` 10.9.6 sets `args: [/usr/local/bin/argocd-server, …]` (no `command`). The GitOps image must provide that path; this is not the cert-manager “flags as argv0” case.

Repo-server `copyutil` is different. The chart default is `cp --update=none`, which RHEL 9 coreutils does not have (`Init:CrashLoopBackOff`). Dex’s copyutil is hardcoded `cp -f` of the same `/usr/local/bin/argocd` binary. Override `argo-cd.repoServer.copyutil.extraArgs` to `-n`.

## Comparison

| Source                                                                                                                                  | Version              | Argo CD    |
| --------------------------------------------------------------------------------------------------------------------------------------- | -------------------- | ---------- |
| Wrapper `argocd/config/shared/argocd/Chart.yaml` (this pin)                                                                             | argo-cd **10.9.6**   | **v3.5.3** |
| argo-helm 10.11.6 (do not use with GitOps 1.22)                                                                                         | 10.11.6              | v3.5.6     |
| [OpenShift GitOps 1.22](https://docs.redhat.com/en/documentation/red_hat_openshift_gitops/1.22/html/release_notes/gitops-release-notes) | GitOps 1.22.0 matrix | **3.5.3**  |
| OpenShift GitOps 1.21                                                                                                                   | 1.21.0               | 3.4.3      |

## Pull secret

`registry.redhat.io` needs `pull-secret` in `argocd`. ECS bootstrap seeds it from SSM `/infra/pull-secret` before Helm and sets `pullSecret.externalSecret.enabled=false` so Helm does not apply the ExternalSecret (ESO CRD is not installed yet; `SkipDryRunOnMissingResource` is Argo CD-only). After ESO syncs, Argo CD creates the ExternalSecret (`creationPolicy: Orphan`) to refresh the Secret.

Bootstrap runs `helm upgrade --install --wait --timeout=10m`. It skips Helm when the `argocd-server` Deployment already exists: re-running bootstrap on a provisioned cluster is a no-op. A timed-out first install can still be skipped because the Deployment may remain even after Helm failure. On Helm failure the task dumps pods, jobs, events, and `helm status` in `argocd`.
