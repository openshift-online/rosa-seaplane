# HyperShift conformance on EKS (`HYPERSHIFT_CONFORMANCE=true`)

An ephemeral environment in conformance mode creates a Seaplane management cluster (MC) with a
public API endpoint, and no regional cluster (RC) EKS cluster. You then create a HostedCluster on
the MC with the `hypershift` CLI, run the OCP conformance suite against the guest cluster, and tear
everything down.

It uses the normal ephemeral flow: the same `make ephemeral-*` targets, the same RC and MC
CodePipelines, and the same Terraform roots. The `HYPERSHIFT_CONFORMANCE=true` flag only changes
what each pipeline does:

- **RC pipeline:** creates only DNS (regional zone, delegation, zone shards, dns-zone-operator role)
  and OIDC (regional-oidc S3 bucket, CloudFront, writer and key-reader roles). No EKS cluster,
  ArgoCD or Platform API.
- **MC pipeline:** creates the usual MC with a public EKS endpoint. It reads the RC's DNS and OIDC
  outputs from RC remote state, as a normal MC does, and installs only what HyperShift needs.

The same targets run locally and in Prow. Conformance environments use the `eph-eks-ci-<ID>` prefix
instead of `eph-<ID>` ("eks-ci" identifies HyperShift conformance on EKS), so they are easy to tell
apart from standard ephemeral environments in the same account pool:

| Item                                     | Name                               |
| ---------------------------------------- | ---------------------------------- |
| Env prefix / `ephemeral-prefix` tag      | `eph-eks-ci-<ID>`                  |
| CI branch                                | `eph-eks-ci-<ID>-<branch>-ci`      |
| RC ID (pipeline, state; DNS + OIDC only) | `eph-eks-ci-<ID>-regional`         |
| MC ID / EKS cluster / pipeline           | `eph-eks-ci-<ID>-mc01`             |
| HostedCluster name / infra ID            | `eph-eks-ci-<ID>-hc01`             |
| HostedCluster base domain                | `eph-eks-ci-<ID>.hc.<pool domain>` |

`ID` is what you pass to `make`; the prefix is derived. In Prow the ID is a hash of `BUILD_ID`
(`eph-eks-ci-<sha6>`). Resources also carry the `hypershift-conformance=true` tag.

`eks-ci` is the default (`HCP_CONFORMANCE_PREFIX_DEFAULT` in the Makefile). Override it per
environment at provision with `make ephemeral-provision … HCP_CONFORMANCE_PREFIX=<prefix>`; the value
is recorded in `.ephemeral-envs` (`CONFORMANCE_PREFIX=`) and reused by later commands, so you don't
pass it again. The full name `eph-<prefix>-<ID>` must be at most 19 characters (IAM role and S3
bucket name limits): with the default `eks-ci`, `ID` is 1-8 lowercase letters or digits.

## Configuration flow

```mermaid
sequenceDiagram
    autonumber
    actor U as User / Prow
    participant M as make / ephemeral-env.sh
    participant O as ephemeral-provider (orchestrator)
    participant G as CI branch (eph-eks-ci-ID-branch-ci)
    participant RC as RC CodePipeline (RC account)
    participant MC as MC CodePipeline (MC account)
    participant K as MC EKS (ArgoCD, HyperShift)
    participant H as HC scripts (customer account)

    U->>M: make ephemeral-provision ID=... HYPERSHIFT_CONFORMANCE=true [EPH_POOL=...]
    M->>M: resolve EPH_POOL (explicit value, else eph-dev)
    M->>M: pick accounts file and SAML role for the pool, record POOL= in .ephemeral-envs
    M->>O: main.py --hypershift-conformance (EPH_POOL in env)
    O->>O: bootstrap central account (state bucket, IAM, CodeBuild projects, pipelines)
    O->>G: inject config (account IDs, hypershift_conformance, exclude_apps, HO image)
    O->>G: render.py (DNS domain eph-dev0 or eph-ci0 from the pool), push
    G-->>RC: push trigger
    RC->>RC: terraform regional-cluster: regional zone + NS delegation (central account)
    RC->>RC: zone shards (DNS shard account) + dns-zone-operator role
    RC->>RC: regional-oidc: S3 bucket, CloudFront, oidc-writer / oidc-key-reader roles
    Note over RC: skipped: EKS, ArgoCD bootstrap, Platform API wait
    G-->>MC: push trigger
    MC->>RC: wait for RC outputs (oidc_*, dns_zone_operator_role_arn) in remote state
    MC->>MC: terraform management-cluster: VPC, EKS (public endpoint), ecs-bootstrap
    MC->>MC: dns-pod-identity (assumes dns-zone-operator role), hypershift-oidc (RC bucket)
    Note over MC: skipped: zoa, kube-applier, observability writers to the RC
    MC->>K: ArgoCD bootstrap (ECS task)
    K->>K: HyperShift operator + external-dns (zone shard domain) Available
    U->>H: make ephemeral-hc-eks-create ID=... RELEASE_IMAGE=...
    H->>H: zone preflight: reuse own zone, clean stale same-name zones, fail if in use
    H->>H: base-domain zone (eph-eks-ci-ID.hc.<pool domain>, owner tags) + IAM OIDC provider
    H->>K: hypershift create cluster aws (OIDC issuer on the RC CloudFront)
    U->>H: make ephemeral-hc-eks-conformance / ephemeral-hc-eks-gather
    U->>H: make ephemeral-hc-eks-delete
    U->>M: make ephemeral-teardown ID=...
    M->>K: sweep leftover HostedClusters, record PV EBS volumes
    M->>O: --teardown: RC and MC pipelines with IS_DESTROY=true, delete pipelines and provisioner
    M->>M: delete recorded EBS volumes
```

### What each pipeline runs

| Step                                     | Normal ephemeral | `HYPERSHIFT_CONFORMANCE=true` |
| ---------------------------------------- | ---------------- | ----------------------------- |
| RC: DNS zones, shards, dns-zone-operator | yes              | yes                           |
| RC: regional-oidc (S3, CloudFront, IAM)  | yes              | yes                           |
| RC: VPC, EKS, API Gateway, DB, ZOA, ...  | yes              | no                            |
| RC: ArgoCD bootstrap                     | yes              | no                            |
| RC: Platform API readiness wait          | yes              | no                            |
| MC: VPC, EKS                             | yes (private)    | yes (public endpoint)         |
| MC: ecs-bootstrap, ArgoCD                | yes              | yes (reduced app set)         |
| MC: dns-pod-identity, hypershift-oidc    | yes              | yes                           |
| MC: zoa, kube-applier, observability     | yes              | no                            |
| MC: ZOA SSM / kube-applier DynamoDB (RC) | yes              | no                            |

## Account pool (`EPH_POOL`)

An ephemeral environment lives in one of two account pools. Each pool has its own control,
RC, MC, customer and DNS shard accounts, and its own DNS domain.

| `EPH_POOL`          | Accounts file (in `rosa-seaplane-internal`)       | SAML role                       | DNS domain                   |
| ------------------- | ------------------------------------------------- | ------------------------------- | ---------------------------- |
| `eph-dev` (default) | `infra/accounts/eph-dev/terragrunt-accounts.json` | `rosa-hyperfleet-eph-dev-admin` | `eph-dev0.rosa.devshift.org` |
| `eph-ci`            | `infra/accounts/eph-ci/terragrunt-accounts.json`  | `rosa-hyperfleet-eph-ci-admin`  | `eph-ci0.rosa.devshift.org`  |

The pool is resolved once, at provision time: an explicit `EPH_POOL` (`eph-dev` or `eph-ci`;
anything else fails), otherwise `eph-dev`. Nothing is inferred from the environment: Prow is not
auto-detected (`OPENSHIFT_CI` and `BUILD_ID` are ignored).

- **Local runs default to `eph-dev`.** Pass `EPH_POOL=eph-ci` to use the CI accounts.
- **Prow:** the step registry exports `EPH_POOL=eph-ci`. A CI job that doesn't set it lands in
  `eph-dev`.
- **The pool is pinned per environment.** It is recorded as `POOL=` in `.ephemeral-envs`, and
  `ephemeral-provision-resume`, `ephemeral-teardown` and the `ephemeral-hc-eks-*` targets reuse it. A
  different explicit `EPH_POOL` for an existing ID is rejected.
- **Your own profiles:** with `RRP_AWS_PROFILES_PRESET=1` or `RRP_ACCOUNTS_FILE`, `EPH_POOL` must
  match the accounts the profiles point at. Otherwise the rendered DNS domain and IAM trusts name
  zones and roles that don't exist in those accounts, and the RC pipeline fails.

## Prerequisites

- `podman` (or `docker`), `aws` CLI v2, `jq`, `uv`, `make`
- SAML access to the pool's control account (see the table above)
- A sibling checkout of `rosa-seaplane-internal` (for the account IDs)
- A pull secret file with access to `quay.io/openshift-release-dev` and the HyperShift operator
  image (`quay.io/acm-d`)
- Push your branch: the ephemeral pipelines and ArgoCD sync from git (`REPO`/`BRANCH`)

## Setup

Run from the `rosa-seaplane` checkout:

```bash
export HCP_CONFORMANCE_PULL_SECRET=/path/to/pull-secret.json   # mounted read-only into the CI image

export ID=t1                                           # 1-8 lowercase letters/digits (default prefix), unique per run
export RELEASE_IMAGE=quay.io/openshift-release-dev/ocp-release:5.0.3-x86_64
ARGS="ID=$ID"
```

AWS profiles (`rrp-ephemeral-{central,rc,mc,customer}`) are written by the `ephemeral-*` targets
for the recorded pool; no separate setup script is needed. The `ephemeral-hc-eks-*` targets run
`scripts/hypershift-conformance/*` in the CI image (`rosa-regional-ci`, built from
`ci/Containerfile`) with those credentials as the `rrp-*` profiles, the same way Prow runs them;
`ephemeral-teardown` also deletes leftover HostedClusters and the MC's PV EBS volumes.

## Run

| Step               | Command                                                                                                                | Expect                                                                                                       |
| ------------------ | ---------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------ |
| 1. Provision       | `make ephemeral-provision $ARGS EPH_POOL=eph-ci HYPERSHIFT_CONFORMANCE=true REPO=<user>/rosa-seaplane BRANCH=<branch>` | RC and MC pipelines succeed; HyperShift operator and external-dns Available                                  |
| 2. Create HC       | `make ephemeral-hc-eks-create $ARGS RELEASE_IMAGE=$RELEASE_IMAGE`                                                      | `HostedCluster ready` (~30-60 min); writes `mgmt_kubeconfig` (MC, 12h token) and `nested_kubeconfig` (guest) |
| 3. Run conformance | `make ephemeral-hc-eks-conformance $ARGS`                                                                              | JUnit in `.hypershift-conformance/$ID/artifacts/junit` (hours); refreshes `mgmt_kubeconfig` if expired       |
| 4. Gather          | `make ephemeral-hc-eks-gather $ARGS`                                                                                   | `.hypershift-conformance/$ID/artifacts/gather/`                                                              |
| 5. Delete HC       | `make ephemeral-hc-eks-delete $ARGS`                                                                                   | each resource `removed` or `not found`; `nested_kubeconfig` removed                                          |
| 6. Teardown        | `make ephemeral-teardown $ARGS`                                                                                        | pipelines destroyed, kubeconfigs removed (artifacts kept), environment `deprovisioned`                       |
| 7. Verify cleanup  | `make ephemeral-list`                                                                                                  | `$ID` shows `deprovisioned`                                                                                  |

`EPH_POOL` and `HYPERSHIFT_CONFORMANCE` are only needed in step 1; later steps read them from
`.ephemeral-envs`.

Notes:

- The kubeconfigs are managed by the steps above. `make ephemeral-hc-eks-kubeconfig $ARGS` (re)writes
  `mgmt_kubeconfig` on its own, e.g. for MC access before step 2 or after the 12h token expires.
- Optional provision inputs: `HO_IMAGE` (HyperShift operator image override, e.g. a PR build).
- A failed provision resumes with `make ephemeral-provision-resume $ARGS`.
- The hc steps are idempotent and can be re-run after a failure or Ctrl-C; `ephemeral-hc-eks-create`
  resumes waiting if the HostedCluster already exists. Change `RELEASE_IMAGE` only after
  `ephemeral-hc-eks-delete`.
- Step 6 alone is enough to clean up: it deletes leftover HostedClusters and the MC's PV EBS
  volumes around the pipeline destroy.
- Conformance options (environment): `TEST_SUITE` (default `openshift/conformance/parallel`),
  `TEST_SKIPS` (basic regex, `\|`-separated; default skips the known HCP failures), `TEST_ARGS`.
- Supported releases: `kubectl --kubeconfig .hypershift-conformance/$ID/mgmt_kubeconfig -n hypershift get cm supported-versions -o jsonpath='{.data}'`.

## Check status

```bash
make ephemeral-list                 # environments, with POOL and conformance mode
```

The token kubeconfigs need no AWS credentials:

```bash
K="kubectl --kubeconfig .hypershift-conformance/$ID/mgmt_kubeconfig"
$K -n argocd get applications                                   # MC apps
$K -n hypershift get deploy operator external-dns               # HyperShift
$K -n clusters get hostedcluster,nodepool                       # HostedCluster progress
kubectl --kubeconfig .hypershift-conformance/$ID/nested_kubeconfig get nodes,clusterversion,co   # guest
```

Pipeline progress is in the central account's CodePipeline console (`eph-eks-ci-$ID-regional-pipeline`,
`eph-eks-ci-$ID-mc01-pipeline`) and in `.ephemeral-artifacts/$ID/`.

## Files

| Path                                  | Contents                                                                                                                                                                             |
| ------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `.ephemeral-envs`                     | one line per environment: ID, state, region, repo, branch, `POOL=`, mode                                                                                                             |
| `.ephemeral-artifacts/<ID>/`          | provision and teardown logs, CodeBuild logs                                                                                                                                          |
| `.hypershift-conformance/<ID>/`       | `mgmt_kubeconfig` (MC, 12h token; written by hc-create, refreshed by conformance), `nested_kubeconfig` and `cluster-name` (removed by hc-delete), `artifacts/` (kept after teardown) |
| `.hypershift-conformance/.work/<ID>/` | extracted `hypershift` / `openshift-tests` binaries, recorded EBS volume IDs, `cleanup-incomplete` (teardown leftovers)                                                              |

## Troubleshooting

| Symptom                                              | Cause / fix                                                                                                                                              |
| ---------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------- |
| RC pipeline fails on the NS delegation or IAM        | `EPH_POOL` doesn't match the accounts in use (e.g. preset eph-ci profiles with the default `eph-dev`); see above                                         |
| `EPH_POOL ... does not match recorded POOL`          | The ID was provisioned in the other pool; drop `EPH_POOL` or use a new ID                                                                                |
| MC pipeline waits on RC outputs                      | The RC pipeline hasn't finished or failed; check `eph-eks-ci-$ID-regional-pipeline`                                                                      |
| Expired credentials during long steps                | Container credentials last ~1h; each `make` call refreshes them. Waits use the 12h token kubeconfig                                                      |
| `HostedCluster ... is being deleted`                 | Finish `make ephemeral-hc-eks-delete` before creating again                                                                                              |
| `removing stale zone <id> (owner=...)`               | Expected: a base-domain zone left by an earlier run with the same name was cleaned up before create                                                      |
| `cleanup incomplete (listed above …)` after teardown | Infra is destroyed but listed resources remain (state `deprovisioning-failed`); re-running teardown won't help. The weekly aws-nuke janitor removes them |
| `base domain <name> is in use by <owner>`            | Another live HostedCluster owns the zone; use another ID, or run `make ephemeral-hc-eks-delete` for that one                                             |
| Stale CI image (e.g. `oc` missing)                   | `podman rmi rosa-regional-ci`; the next run rebuilds it from `ci/Containerfile`                                                                          |

## Prow

TBD: `openshift/release` step registry. The scripts run directly in the CI image
(`rosa-regional-platform-ci`) with the `rrp-*` profiles from `/var/run/rosa-credentials/aws_config`;
no `.ephemeral-envs` or podman. Wiring:

| Step            | Command                                                                     | Notes                                                                                                           |
| --------------- | --------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------- |
| provision       | existing `rosa-seaplane-provision`                                          | ref env `EPH_POOL=eph-ci`, `HYPERSHIFT_CONFORMANCE=true` (optional `HO_IMAGE`); writes `$SHARED_DIR/eph-prefix` |
| hc-create       | `scripts/hypershift-conformance/hc.sh create`                               | `RELEASE_IMAGE`, `HCP_CONFORMANCE_PULL_SECRET`; prefix read from `$SHARED_DIR/eph-prefix`                       |
| conformance     | `scripts/hypershift-conformance/conformance.sh`                             | or the release `hypershift-conformance` chain (`mgmt_kubeconfig`, `nested_kubeconfig`)                          |
| gather (post)   | `scripts/hypershift-conformance/gather.sh`                                  | best effort                                                                                                     |
| teardown (post) | `teardown.sh pre`; `main.py --teardown`; `teardown.sh post` in **one** step | same env as provision; synchronous teardown (`post` needs the MC destroyed)                                     |
