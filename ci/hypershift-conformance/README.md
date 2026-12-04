# HyperShift conformance on EKS (`hypershift-conformance` profile)

CI-only profile that creates a Seaplane-shaped EKS management cluster (MC) with a public API
endpoint, creates a HostedCluster on it with the `hypershift` CLI, runs the OCP conformance
suite against the guest cluster, and tears everything down. There is no regional cluster.

The same `make` targets run locally and in Prow. Resources are named `hypershift-eks-<ID>`.

## Prerequisites

- `podman` (or `docker`), `aws` CLI v2, `jq`, `uv`, `make`
- SAML access to the eph-ci control account (`rosa-hyperfleet-eph-ci-admin`)
- A sibling checkout of `rosa-seaplane-internal` (for the eph-ci account IDs)
- A pull secret file with access to `quay.io/openshift-release-dev` and the HyperShift operator
  image (`quay.io/acm-d`)
- Until the profile is merged to `main`, push your branch: ArgoCD on the MC syncs from git
  (`REPO`/`BRANCH`)

## Setup

Run from the `rosa-seaplane` checkout:

```bash
eval "$(scripts/hypershift-conformance/aws-config-local.sh)"   # rrp-* profiles for eph-ci
for p in rrp-central rrp-rc rrp-mc rrp-customer; do aws sts get-caller-identity --profile "$p" --query Arn --output text; done

export HYPERSHIFT_EKS_CONTAINER=1                     # run in the CI image, like Prow
export HYPERSHIFT_EKS_PULL_SECRET=/path/to/pull-secret.json
# export HYPERSHIFT_EKS_HOST_AWS=/path/to/plain/aws  # only if `aws` on PATH is a proxy wrapper

export ID=t1                                          # 1-8 lowercase letters/digits, unique per run
export RELEASE_IMAGE=quay.io/openshift-release-dev/ocp-release:5.0.3-x86_64
ARGS="ID=$ID REPO=<github-user>/rosa-seaplane BRANCH=<branch>"   # drop REPO/BRANCH once merged
```

## Run

| Step               | Command                                                            | Expect                                                                  |
| ------------------ | ------------------------------------------------------------------ | ----------------------------------------------------------------------- |
| 1. Create MC       | `make hypershift-eks-mc-up $ARGS`                                  | `HyperShift operator is available`, timing table (~30-45 min)           |
| 2. Create HC       | `make hypershift-eks-hc-create $ARGS RELEASE_IMAGE=$RELEASE_IMAGE` | `HostedCluster ready`, timing table (~30-60 min)                        |
| 3. Run conformance | `make hypershift-eks-conformance $ARGS`                            | JUnit in `.hypershift-eks/$ID/artifacts/junit` (full suite takes hours) |
| 4. Gather          | `make hypershift-eks-gather $ARGS`                                 | `.hypershift-eks/$ID/artifacts/hypershift-eks-gather/`                  |
| 5. Delete HC       | `make hypershift-eks-hc-delete $ARGS`                              | each resource `removed` or `not found`                                  |
| 6. Delete MC       | `make hypershift-eks-mc-down $ARGS`                                | `MC hypershift-eks-<ID> destroyed`                                      |
| 7. Verify cleanup  | `make hypershift-eks-mc-list`                                      | no row for `<ID>`                                                       |

Notes:

- Every step is idempotent and can be re-run after a failure or Ctrl-C; `hc-create` resumes
  waiting if the HostedCluster already exists. Change `RELEASE_IMAGE` only after `hc-delete`.
- Step 6 alone is enough to clean up: it deletes leftover HostedClusters before destroying the MC.
- Conformance options (environment): `TEST_SUITE` (default `openshift/conformance/parallel`),
  `TEST_SKIPS` (basic regex, `\|`-separated; default skips the known HCP failures), `TEST_ARGS`.
- Supported releases: `kubectl --kubeconfig .hypershift-eks/$ID/mgmt_kubeconfig -n hypershift get cm supported-versions -o jsonpath='{.data}'`.

## Check status

List all runs (read-only; no `ID` needed):

```bash
make hypershift-eks-mc-list        # MCs; NO-CLUSTER = Terraform state left, run mc-down ID=<id>
make hypershift-eks-hc-list        # HostedClusters and NodePools on every MC (ID=<id> for one)
```

The token kubeconfigs need no AWS credentials:

```bash
K="kubectl --kubeconfig .hypershift-eks/$ID/mgmt_kubeconfig"
$K -n argocd get applications                                   # MC apps
$K -n clusters get hostedcluster,nodepool                       # HostedCluster progress
$K -n clusters-hypershift-eks-$ID get pods | grep -vE 'Running|Completed'
kubectl --kubeconfig .hypershift-eks/$ID/nested_kubeconfig get nodes,clusterversion,co   # guest
```

## Files

| Path                          | Contents                                                                         |
| ----------------------------- | -------------------------------------------------------------------------------- |
| `.hypershift-eks/<ID>/`       | `mgmt_kubeconfig` (12h token), `nested_kubeconfig`, `cluster-name`, `artifacts/` |
| `.hypershift-eks/.work/<ID>/` | Terraform data dir, extracted `hypershift` / `openshift-tests` binaries          |

## Troubleshooting

| Symptom                               | Cause / fix                                                                                         |
| ------------------------------------- | --------------------------------------------------------------------------------------------------- |
| `BPTools Error: Proxy Unavailable`    | `aws` on PATH is a proxy wrapper; set `HYPERSHIFT_EKS_HOST_AWS` to a plain `aws` binary             |
| Expired credentials during long steps | Container credentials last ~1h; each `make` call refreshes them. Waits use the 12h token kubeconfig |
| `HostedCluster ... is being deleted`  | Finish `make hypershift-eks-hc-delete` before creating again                                        |
| Stale CI image (e.g. `oc` missing)    | `podman rmi rosa-regional-ci`; the next run rebuilds it from `ci/Containerfile`                     |

## Prow

TBD: `openshift/release` step registry `rosa-seaplane-hypershift-eks-*` and the
`rosa-seaplane-hypershift-eks-conformance` workflow.
