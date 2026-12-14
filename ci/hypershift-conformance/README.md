# HyperShift conformance on EKS (`CONFIG=MC_ONLY`)

An ephemeral environment provisioned with `CONFIG=MC_ONLY` creates a Seaplane management cluster
(MC) with a public API endpoint, and no regional cluster (RC) EKS cluster. You then create a
HostedCluster on the MC with the `hypershift` CLI, run the OCP conformance suite against the guest
cluster, and tear everything down.

It uses the normal ephemeral flow: the same `make ephemeral-*` targets, the same RC and MC
CodePipelines, and the same Terraform roots. `CONFIG=MC_ONLY` selects the
[`config/mc-only/`](../../config/mc-only/defaults.yaml) profile (rendered to `deploy/mc-only/`),
which inherits `config/ephemeral/` and sets capability flags:

| Flag (config key)                                    | `mc-only` value | Effect                                                                 |
| ---------------------------------------------------- | --------------- | ---------------------------------------------------------------------- |
| `regional_cluster.enable_regional_platform`          | `false`         | RC root creates only DNS and OIDC (no EKS, ArgoCD or Platform API)     |
| `management_cluster_defaults.enable_zoa`             | `false`         | no ZOA Lambda on the MC (it needs the RC platform)                     |
| `management_cluster_defaults.endpoint_public_access` | `true`          | public MC API endpoint, so local and Prow runs can reach it            |
| `management_cluster_defaults.public_access_cidrs`    | `["0.0.0.0/0"]` | Prow has no stable egress IPs; access still needs IAM / a bearer token |
| `management_cluster_defaults.hcp_slot_count`         | `1`             | one HCP slot (one HostedCluster per MC)                                |

Everything else (names, accounts, DNS domain, teardown) is a normal ephemeral environment:

| Item                                     | Name                        |
| ---------------------------------------- | --------------------------- |
| Env prefix / `ephemeral-prefix` tag      | `eph-<ID>`                  |
| RC ID (pipeline, state; DNS + OIDC only) | `eph-<ID>-regional`         |
| MC ID / EKS cluster / pipeline           | `eph-<ID>-mc01`             |
| HostedCluster name / infra ID            | `eph-<ID>-hc01`             |
| HostedCluster base domain                | `eph-<ID>.hc.<pool domain>` |

Local runs use the eph-dev accounts and the `eph-dev0` domain; Prow runs use eph-ci (`eph-ci0`).

## Configuration flow

```mermaid
sequenceDiagram
    autonumber
    actor U as User / Prow
    participant M as make / ephemeral-env.sh
    participant O as ephemeral-provider (orchestrator)
    participant G as CI branch
    participant RC as RC CodePipeline (RC account)
    participant MC as MC CodePipeline (MC account)
    participant K as MC EKS (ArgoCD, HyperShift)
    participant H as HC scripts (customer account)

    U->>M: make ephemeral-provision CONFIG=MC_ONLY [ID=...] [REPO=... BRANCH=...]
    M->>M: check config/mc-only/ exists, record CONFIG=MC_ONLY in .ephemeral-envs
    M->>O: main.py --config MC_ONLY
    O->>O: bootstrap central account (state bucket, IAM, CodeBuild projects, pipelines)
    O->>G: inject account IDs into config/mc-only/, render.py, push
    G-->>RC: push trigger
    RC->>RC: terraform regional-cluster: regional zone + NS delegation, zone shards, dns-zone-operator role
    RC->>RC: regional-oidc: S3 bucket, CloudFront, oidc-writer / oidc-key-reader roles
    Note over RC: enable_regional_platform=false: no EKS, ArgoCD bootstrap or Platform API wait
    G-->>MC: push trigger
    MC->>RC: wait for RC outputs (oidc_*, dns_zone_operator_role_arn) in remote state
    MC->>MC: terraform management-cluster: VPC, EKS (public endpoint), ecs-bootstrap
    MC->>MC: dns-pod-identity (assumes dns-zone-operator role), hypershift-oidc (RC bucket)
    Note over MC: enable_zoa=false: no ZOA Lambda, ZOA SSM or kube-applier DynamoDB
    MC->>K: ArgoCD bootstrap (ECS task)
    K->>K: HyperShift operator + external-dns (zone shard domain) Available
    U->>H: make ephemeral-hc-create ID=... RELEASE_IMAGE=...
    H->>H: zone preflight: reuse own zone, clean stale same-name zones, fail if in use
    H->>H: base-domain zone (eph-ID.hc.<pool domain>, owner tags) + IAM OIDC provider
    H->>K: hypershift create cluster aws (OIDC issuer on the RC CloudFront)
    H->>K: kubectl wait: HostedCluster Available, NodePools AllMachinesReady, guest ClusterVersion Available
    U->>H: make ephemeral-hc-conformance (suite, then gather diagnostics)
    U->>H: make ephemeral-hc-delete (optional; teardown also removes the HostedCluster)
    U->>M: make ephemeral-teardown ID=...
    M->>K: sweep leftover HostedClusters (guest infra, OIDC provider, base-domain zone)
    M->>O: --teardown: RC and MC pipelines with IS_DESTROY=true, delete pipelines and provisioner
    M->>M: report anything the sweep left behind
```

### What each pipeline runs

| Step                                     | Normal ephemeral | `CONFIG=MC_ONLY`      |
| ---------------------------------------- | ---------------- | --------------------- |
| RC: DNS zones, shards, dns-zone-operator | yes              | yes                   |
| RC: regional-oidc (S3, CloudFront, IAM)  | yes              | yes                   |
| RC: VPC, EKS, API Gateway, DB, ZOA, ...  | yes              | no                    |
| RC: ArgoCD bootstrap                     | yes              | no                    |
| RC: Platform API readiness wait          | yes              | no                    |
| MC: VPC, EKS                             | yes (private)    | yes (public endpoint) |
| MC: ecs-bootstrap, ArgoCD                | yes              | yes                   |
| MC: dns-pod-identity, hypershift-oidc    | yes              | yes                   |
| MC: ZOA Lambda                           | yes              | no                    |
| MC: ZOA SSM / kube-applier DynamoDB (RC) | yes              | no                    |

The other MC components (kube-applier, observability writers, ecr-creds-sync) are deployed as in a
normal ephemeral MC.

## Prerequisites

- `podman` (or `docker`), `aws` CLI v2, `jq`, `uv`, `make`
- SAML access to the eph-dev control account (as for any `make ephemeral-*` target)
- A sibling checkout of `rosa-seaplane-internal` (for the account IDs)
- A pull secret file with access to `quay.io/openshift-release-dev` and the HyperShift operator
  image
- Push your branch: the ephemeral pipelines and ArgoCD sync from git (`REPO`/`BRANCH`)

## Setup

Run from the `rosa-seaplane` checkout:

```bash
export HCP_CONFORMANCE_PULL_SECRET=/path/to/pull-secret.json   # mounted read-only into the CI image
export ID=t1                                                   # optional; generated if omitted
export RELEASE_IMAGE=quay.io/openshift-release-dev/ocp-release:4.20.0-multi
```

Use a `-multi` release image: the `hypershift` CLI checks the release architecture against the
MC API server's platform, which is not stable on EKS, so a single-arch image can fail that check
intermittently.

AWS profiles are written by the `ephemeral-*` targets. The `ephemeral-hc-*` targets run
`ci/hypershift-conformance/*` in the CI image (`rosa-regional-ci`, built from `ci/Containerfile`)
with those credentials as the `rrp-*` profiles, the same way Prow runs them.

## Run

| Step                    | Command                                                                                    | Expect                                                                                                                                       |
| ----------------------- | ------------------------------------------------------------------------------------------ | -------------------------------------------------------------------------------------------------------------------------------------------- |
| 1. Provision            | `make ephemeral-provision CONFIG=MC_ONLY ID=$ID REPO=<user>/rosa-seaplane BRANCH=<branch>` | RC and MC pipelines succeed; HyperShift operator and external-dns Available                                                                  |
| 2. Create HC            | `make ephemeral-hc-create ID=$ID RELEASE_IMAGE=$RELEASE_IMAGE`                             | `HostedCluster ready` (~30-60 min); writes `mgmt_kubeconfig` (MC, 12h token) and `nested_kubeconfig` (guest); gathers diagnostics on failure |
| 3. Run conformance      | `make ephemeral-hc-conformance ID=$ID`                                                     | JUnit in `.hypershift-conformance/$ID/artifacts/junit` (hours), then diagnostics in `artifacts/gather/`                                      |
| 4. Delete HC (optional) | `make ephemeral-hc-delete ID=$ID`                                                          | each resource `removed` or `not found`; `nested_kubeconfig` removed. Only needed to recreate the HostedCluster without a teardown            |
| 5. Teardown             | `make ephemeral-teardown ID=$ID`                                                           | pipelines destroyed, kubeconfigs removed (artifacts kept), environment `deprovisioned`                                                       |
| 6. Verify cleanup       | `make ephemeral-list`                                                                      | `$ID` shows `deprovisioned`                                                                                                                  |

`CONFIG=MC_ONLY` is only needed in step 1: it is recorded in `.ephemeral-envs` and later commands
reuse it (a different explicit `CONFIG` for an existing ID is rejected). The `ephemeral-hc-*`
targets refuse environments that were not provisioned with `CONFIG=MC_ONLY`.

Notes:

- `mgmt_kubeconfig` is rewritten by every `ephemeral-hc-create` run (idempotent) and refreshed by
  `ephemeral-hc-conformance` when expired.
- To test a HyperShift operator build, set its image in your branch's
  `argocd/config/management-cluster/hypershift/values.yaml`; the CLI is extracted from the image
  running on the MC.
- A failed provision resumes with `make ephemeral-provision-resume ID=$ID`.
- The hc steps are idempotent and can be re-run after a failure or Ctrl-C;
  `ephemeral-hc-create` skips the create and only waits if the HostedCluster already exists.
  Change `RELEASE_IMAGE` only after `ephemeral-hc-delete`.
- `ephemeral-hc-create` waits with `kubectl wait` (HostedCluster and NodePool timeout
  `HCP_CONFORMANCE_HC_WAIT_SECONDS`, default 3600; guest 3600); on a timeout it gathers
  diagnostics into `artifacts/gather/`; see also the status commands below.
- Step 5 alone is enough to clean up: it deletes leftover HostedClusters before the pipeline
  destroy. EBS volumes of the MC's PersistentVolumes are left to the aws-nuke janitor, as for any
  ephemeral environment.
- Conformance options (environment): `TEST_SUITE` (default `openshift/conformance/parallel`),
  `TEST_SKIPS` (basic regex, `\|`-separated; default skips the known HCP failures), `TEST_ARGS`.
- Supported releases: `kubectl --kubeconfig .hypershift-conformance/$ID/mgmt_kubeconfig -n hypershift get cm supported-versions -o jsonpath='{.data}'`.

## Check status

```bash
make ephemeral-list                 # environments; the CONFIG column shows MC_ONLY
```

The token kubeconfigs need no AWS credentials:

```bash
K="kubectl --kubeconfig .hypershift-conformance/$ID/mgmt_kubeconfig"
$K -n argocd get applications                                   # MC apps
$K -n hypershift get deploy operator external-dns               # HyperShift
$K -n clusters get hostedcluster,nodepool                       # HostedCluster progress
kubectl --kubeconfig .hypershift-conformance/$ID/nested_kubeconfig get nodes,clusterversion,co   # guest
```

Pipeline progress is in the central account's CodePipeline console (`eph-$ID-regional-pipeline`,
`eph-$ID-mc01-pipeline`) and in `.ephemeral-artifacts/$ID/`.

## Files

| Path                                  | Contents                                                                                                                                                                             |
| ------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `.ephemeral-envs`                     | one line per environment: ID, state, region, repo, branch, `CONFIG=MC_ONLY`                                                                                                          |
| `.ephemeral-artifacts/<ID>/`          | provision and teardown logs, CodeBuild logs                                                                                                                                          |
| `.hypershift-conformance/<ID>/`       | `mgmt_kubeconfig` (MC, 12h token; written by hc-create, refreshed by conformance), `nested_kubeconfig` and `cluster-name` (removed by hc-delete), `artifacts/` (kept after teardown) |
| `.hypershift-conformance/.work/<ID>/` | extracted `hypershift` / `openshift-tests` binaries, `cleanup-incomplete` (teardown leftovers)                                                                                       |

## Troubleshooting

| Symptom                                              | Cause / fix                                                                                                                                              |
| ---------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `CONFIG=... does not match the recorded CONFIG=...`  | The ID was provisioned with another profile; drop `CONFIG` or use a new ID                                                                               |
| `... is not a CONFIG=MC_ONLY environment`            | `ephemeral-hc-*` on a normal ephemeral environment; provision one with `CONFIG=MC_ONLY`                                                                  |
| MC pipeline waits on RC outputs                      | The RC pipeline hasn't finished or failed; check `eph-$ID-regional-pipeline`                                                                             |
| Release architecture check fails on create           | Use a `-multi` release image (see Setup)                                                                                                                 |
| Expired credentials during long steps                | Container credentials last ~1h; each `make` call refreshes them. Waits use the 12h token kubeconfig                                                      |
| `HostedCluster ... is being deleted`                 | Finish `make ephemeral-hc-delete` before creating again                                                                                                  |
| `removing stale zone <id> (owner=...)`               | Expected: a base-domain zone left by an earlier run with the same name was cleaned up before create                                                      |
| `base domain <name> is in use by <owner>`            | Another live HostedCluster owns the zone; use another ID, or run `make ephemeral-hc-delete` for that one                                                 |
| `cleanup incomplete (listed above …)` after teardown | Infra is destroyed but listed resources remain (state `deprovisioning-failed`); re-running teardown won't help. The weekly aws-nuke janitor removes them |
| Stale CI image (e.g. `oc` missing)                   | `podman rmi rosa-regional-ci`; the next run rebuilds it from `ci/Containerfile`                                                                          |

## Prow

Follow-up: `openshift/release` step registry. The scripts run directly in the CI image with the
`rrp-*` profiles from `/var/run/rosa-credentials/aws_config`; no `.ephemeral-envs` or podman.
Planned wiring:

| Step            | Command                                                                     | Notes                                                                                     |
| --------------- | --------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------- |
| provision       | existing `rosa-seaplane-provision`                                          | `main.py --config MC_ONLY`; writes `$SHARED_DIR/eph-prefix`                               |
| hc-create       | `ci/hypershift-conformance/hc.sh create`                                    | `RELEASE_IMAGE`, `HCP_CONFORMANCE_PULL_SECRET`; prefix read from `$SHARED_DIR/eph-prefix` |
| conformance     | `ci/hypershift-conformance/conformance.sh`                                  | or the release `hypershift-conformance` chain (`mgmt_kubeconfig`, `nested_kubeconfig`)    |
| gather (post)   | `ci/hypershift-conformance/gather.sh`                                       | best effort                                                                               |
| teardown (post) | `teardown.sh pre`; `main.py --teardown`; `teardown.sh post` in **one** step | `--config MC_ONLY` as in provision; synchronous teardown (`post` runs after the destroy)  |
