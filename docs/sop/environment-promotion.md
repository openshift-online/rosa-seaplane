# Environment Promotion (int → stage)

Operational procedure for promoting a rosa-seaplane revision from int to
stage. See [environment pinning design](../design/environment-pinning.md)
for how the mechanism works.

**Operating principle.** Stage is pre-production: a wrong _accept_ costs a
rollback (~30-60 minutes), not a customer incident. The fast path below is
what you should normally run; the [extended evidence](#extended-evidence-and-when-it-applies)
section holds the full checks and states exactly when each applies. Every
escalation trigger is objective, so a reviewer can still enforce the process.

## Prerequisites

- `aws` CLI authenticated for the environment accounts, `git`, `kubectl`,
  `jq`, `skopeo`, and a checkout of rosa-seaplane
- Stage pipelines provisioned with **full-clone source artifacts**
  (`OutputArtifactFormat: CODEBUILD_CLONE_REF`, see
  [environment pinning design](../design/environment-pinning.md)). The pin
  checkout fails without it; a bootstrap re-run re-upserts the pipeline
  definitions when they change
- Access to the SRE UI (see [SRE UI Access](sre-ui-access.md)) or the
  bastions (`make int-bastion-rc`, `make stage-bastion-rc`, and the `-mc`
  variants)

## Fast path

Run the fast path when **all** of these hold. Any condition that fails points
to the extended section that replaces it:

| #   | Condition                                                                             | If it fails                                                                             |
| --- | ------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------- |
| 1   | The candidate merged to `main` **at most 2 days ago**                                 | [Full soak evidence](#full-soak-evidence) (and [image pullability](#image-pullability)) |
| 2   | The latest nightly-integration run **passed** and started after the candidate's merge | [Nightly attribution](#nightly-attribution)                                             |
| 3   | **No active alerts** on int or on stage                                               | Stop — investigate before promoting                                                     |
| 4   | Nothing merged to **rosa-seaplane-internal** since the previous promotion             | [internal alignment](#rosa-seaplane-internal-alignment)                                 |
| 5   | At least one previous SHA promotion has happened                                      | Read [Rollback → First promotion](#rollback) before starting                            |

Set the candidate once; everything below is copy-paste ready:

```bash
export CANDIDATE_HASH=<candidate-hash>   # the commit being promoted
```

### 1. Candidate is on main

```bash
git fetch origin main
git merge-base --is-ancestor "${CANDIDATE_HASH}" origin/main && echo "on main"
```

### 2. Nightly passed on int

The [nightly-integration](https://prow.ci.openshift.org/job-history/gs/test-platform-results-public/logs/periodic-ci-openshift-online-rosa-seaplane-main-nightly-integration)
job runs the e2e suite against int daily at 04:00 UTC. The latest run must
have **passed** and started after the candidate's merge (merge time is the
deliberate proxy — int deploys merges within minutes; the stricter form is
[nightly attribution](#nightly-attribution)). If the nightly predates the
candidate, wait or trigger it manually (see
[ci/README.md](../../ci/README.md#triggering-the-e2e-job-manually)):

```bash
curl -X POST 'https://gangway-ci.apps.master.ci.devcluster.openshift.com/v1/executions' \
  -H 'Authorization: Bearer <token>' \
  -d '{"job_name": "periodic-ci-openshift-online-rosa-seaplane-main-nightly-integration", "job_execution_type": "1"}'
```

### 3. int and stage are healthy

Both environments must pass — do not promote into or from a degraded
environment. Run this block on the **int RC bastion** (`make int-bastion-rc`),
then on the **stage RC bastion** (`make stage-bastion-rc`):

```bash
kubectl -n monitoring port-forward svc/monitoring-alertmanager 9093:9093 &
curl -s http://localhost:9093/api/v2/alerts \
  | jq '[.[] | select(.status.state == "active")] | length'
# Expect: 0
kill %1

APPS=$(kubectl get applications -n argocd --no-headers \
  -o custom-columns=SYNC:.status.sync.status,HEALTH:.status.health.status)
test -n "${APPS}" || { echo "ERROR: no ArgoCD Applications found"; exit 1; }
printf '%s\n' "${APPS}" | grep -vc 'Synced.*Healthy'
# Expect: 0
```

**Errors-and-empty rule:** a kubectl error or an empty application list is a
failed check, never a count of 0. (Alerts that fired and resolved during the
candidate's soak are not covered here — [full soak
evidence](#full-soak-evidence) adds that when it matters.)

### 4. rosa-seaplane-internal is quiet

Anything merged since the previous promotion escalates to the [full
alignment check](#rosa-seaplane-internal-alignment):

```bash
git -C /path/to/rosa-seaplane-internal fetch origin main
git -C /path/to/rosa-seaplane-internal log --oneline --since="<previous-promotion-date>" origin/main
# Empty → aligned, nothing to do.
```

### 5. Enumerate what the promotion ships

Doubles as the change summary for the announce step. Fresh candidates are
covered by int's soak; [image pullability](#image-pullability) applies only
to stale ones.

```bash
# Konflux-built components:
for f in seaplane-api seaplane-operator; do
  git show "${CANDIDATE_HASH}:argocd/config/regional-cluster/${f}/values.yaml" \
    | grep -E "registry:|repository:|tag:"
done

# Operand images (compose the ref from registry + repository + tag); the
# remaining image-bearing values files (grafana, thanos, loki, …) follow the
# same pattern:
for f in kube-applier cloudwatch-exporter monitoring; do
  git show "${CANDIDATE_HASH}:argocd/config/management-cluster/${f}/values.yaml" \
    | grep -E "registry:|repository:|tag:"
done
```

### 6. Review the delta the promotion ships

The promotion PR diff shows only the pin value — the delta it ships lives in
git. Anchor the range to the revision stage **actually runs**, not to the
pin in config. Read the baseline on **both stage clusters** (separate
ArgoCD instances; pipelines have no cross-pipeline ordering) — on the stage
RC bastion, then on the MC bastion:

```bash
kubectl get application root -n argocd -o json \
  | jq '{revision: .status.sync.revision, sync: .status.sync.status}'
```

Do not promote unless, on **both** clusters:

- `sync=Synced` — after a failed sync, `status.sync.revision` names the
  **attempted** revision, not what runs
- the revision is **non-empty and equal across RC and MC** — a divergence
  means one pipeline converged and the other did not; investigate it

Then review in your **local rosa-seaplane checkout** (the bastion sessions
have no repository history):

```bash
PREV_RUNS=<the revision read on both stage clusters>
test -n "${PREV_RUNS}" || { echo "ERROR: empty baseline"; exit 1; }
git fetch origin main
git log --oneline "${PREV_RUNS}..${CANDIDATE_HASH}"

# Sizing for system-level changes:
#   git diff --stat "${PREV_RUNS}..${CANDIDATE_HASH}" -- terraform/ scripts/ argocd/
```

### 7. Announce

Post in `#team-rosa-seaplane` before merging so on-call knows stage is about
to converge:

```
Promoting stage to <short-hash> (<one-line summary of what it contains>).
Int soak: <N>h, e2e green, no active alerts. Pipelines will run ~30m.
```

### 8. Promotion PR

```bash
git checkout -b promote-stage-<short-hash> origin/main
# Edit config/stage/defaults.yaml: git.revision: ${CANDIDATE_HASH}
make render   # regenerates deploy/stage/** with pinned_revision
git add config/stage/ deploy/stage/
git commit -m "promote stage to <short-hash>"
```

Open the PR, get review, merge. The rendered diff under `deploy/stage/**`
triggers the stage RC and MC pipelines automatically.

### 9. Watch the pipelines

Stage's central account:

```bash
aws codepipeline list-pipeline-executions --pipeline-name regional-pipeline --max-results 3
aws codepipeline list-pipeline-executions --pipeline-name mc01-pipeline --max-results 3
# Wait for both to report Succeeded
```

### 10. Verify ArgoCD synced the applications on the RC and MC

On the stage RC (`make stage-bastion-rc`), then on the MC
(`make stage-bastion-mc`):

```bash
# Root Application: TARGET must equal the new pinned hash, Synced/Healthy
kubectl get application root -n argocd \
  -o custom-columns=TARGET:.spec.source.targetRevision,SYNC:.status.sync.status,HEALTH:.status.health.status

# Cluster-secret annotation must equal the new pin
kubectl get secret local-cluster-identity -n argocd \
  -o jsonpath='{.metadata.annotations.git_revision}{"\n"}'

# All apps Synced/Healthy; wrapper apps at the new pin (multi-source
# `revisions`), wrapper-rendered children at their component chart pins:
kubectl get applications -n argocd -o json \
  | jq '[.items[] | {name: .metadata.name, sync: .status.sync.status,
                     health: .status.health.status,
                     revision: .status.sync.revision,
                     revisions: .status.sync.revisions}]'
```

Or confirm the same in the SRE UI
([stage ArgoCD](sre-ui-access.md#stage-environment)).

### 11. Post-promotion watch

Stage alerting already pages on-call (see the
[testing strategy](../design/testing-strategy.md)) — **rely on it for the
first 2 hours** instead of manual polling. If an alert fires, re-check
before deciding on a rollback (the same errors-and-empty rule from step 3
applies):

```bash
# Alerts (stage RC bastion) — expect 0:
kubectl -n monitoring port-forward svc/monitoring-alertmanager 9093:9093 &
curl -s http://localhost:9093/api/v2/alerts \
  | jq '[.[] | select(.status.state == "active")] | length'
kill %1

# App health (both clusters) — expect 0:
APPS=$(kubectl get applications -n argocd --no-headers \
  -o custom-columns=NAME:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status)
test -n "${APPS}" || { echo "ERROR: no ArgoCD Applications found"; exit 1; }
printf '%s\n' "${APPS}" | grep -vc "Synced.*Healthy"

# Hosted clusters (stage MC bastion) — every row KAS=True and READY=True:
kubectl get hostedclusters -A \
  -o custom-columns='NAME:.metadata.name,VERSION:.status.version.history[0].version,KAS:.status.conditions[?(@.type=="KubeAPIServerAvailable")].status'
kubectl get nodepools -A \
  -o custom-columns='NAME:.metadata.name,READY:.status.conditions[?(@.type=="Ready")].status'
```

**Rollback trigger**: any sustained firing alert attributable to the
promotion, or any application stuck `Progressing`/`Degraded` for more than
15 minutes → run the [rollback](#rollback).

## Extended evidence (and when it applies)

Each subsection is the full form of a fast-path check, applied under the
objective trigger stated in its first line.

### Full soak evidence

**Replaces fast-path conditions 1-3 when the candidate is older than ~2
days, when int showed any instability, or when the promotion is high-risk
enough to want exact-tree evidence.**

Int must have run the candidate's **own revision** for at least **4 hours**
with green apps and no alert firing in the window. The current history entry
alone is not evidence — it may be a descendant that superseded the candidate
minutes after it merged.

On the int RC bastion (`make int-bastion-rc`), confirm int is unpinned and
find the candidate's own history entry:

```bash
kubectl get application root -n argocd \
  -o jsonpath='{.spec.source.targetRevision}{"\n"}'
# → main (int is unpinned; apps track HEAD)

kubectl get application root -n argocd -o json \
  | jq --arg cand "${CANDIDATE_HASH}" '.status.history as $h | .status.sync.revision as $current
        | [$h[] | select(.revision | startswith($cand))
           | {revision, deployedAt, finishedAt, isCurrent: (.revision == $current)}]'
# No row → int never deployed the candidate; stop.
# Soak = now − deployedAt for the current entry, finishedAt − deployedAt
# otherwise; require ≥ 4 hours.
```

History entries carry no health field — establish it separately. If the
candidate is current, the (fast-path) apps check must be green right now;
and no alert may have fired during the soak window (a fired-and-resolved
alert is invisible to the active-alert count). Query int's Prometheus across
the window, using the timestamps above:

```bash
# For a completed entry, substitute its finishedAt into the SOAK_END line:
SOAK_START=$(date -u -d "<deployedAt>" +%Y-%m-%dT%H:%M:%SZ)
SOAK_END=$(date -u +%Y-%m-%dT%H:%M:%SZ)

kubectl -n monitoring port-forward svc/monitoring-prometheus 9090:9090 &
curl -s 'http://localhost:9090/api/v1/query_range' \
  --data-urlencode 'query=max by (alertname) (max_over_time(ALERTS{alertstate="firing"}[5m]))' \
  --data-urlencode "start=${SOAK_START}" \
  --data-urlencode "end=${SOAK_END}" \
  --data-urlencode 'step=120' \
  | jq '[.data.result[] | .metric.alertname] | unique'
# Expect: [] — any listed alert fired during the soak; investigate.
kill %1
```

Then check every application is Synced and Healthy (multi-source wrapper
apps report `revisions`, a list — their singular `revision` is empty):

```bash
kubectl get applications -n argocd -o json \
  | jq '[.items[] | {name: .metadata.name, sync: .status.sync.status,
                     health: .status.health.status,
                     revision: .status.sync.revision,
                     revisions: .status.sync.revisions}]'
# Wrapper apps (rosa-seaplane chart wrappers, multi-source): the
# rosa-seaplane entries within `revisions` match the candidate (or a
# descendant — int tracks HEAD).
# Wrapper-rendered children (platform-api, seaplane-operator,
# ecr-creds-sync): `revision` equals their component chart pin in the
# candidate's wrapper — not the rosa-seaplane candidate hash.
```

Repeat on the int MC (`make int-bastion-mc`). Optionally, with **int's**
central account credentials, confirm the delivering pipeline execution:

```bash
aws codepipeline list-pipeline-executions --pipeline-name regional-pipeline \
  --max-results 5 \
  --query 'pipelineExecutionSummaries[*].{Status:status,SHA:sourceRevisions[0].revisionId,Start:startTime}'
```

### Nightly attribution

**Replaces fast-path step 2 when the nightly failed while int looked green,
a failure must be attributed precisely, or the only passing nightly is old
relative to the candidate.**

1. The run must have started **after int deployed the candidate** — merge
   time is not deployment evidence. Use the candidate's `deployedAt` from the
   history entry in [full soak evidence](#full-soak-evidence) (or the
   pipeline executions above).
2. **Both int clusters must have been stable on the candidate for the whole
   run** — a run that merely started on the candidate is not evidence for
   it. Reject the run if any application deployed any other revision inside
   the run window:

```bash
export RUN_START=$(date -u -d "<run start from the Prow job page>" +%Y-%m-%dT%H:%M:%SZ)
export RUN_END=$(date -u -d "<run end from the Prow job page>" +%Y-%m-%dT%H:%M:%SZ)

# On the int RC bastion, then repeat on the int MC bastion:
kubectl get applications -n argocd -o json \
  | jq -r --arg start "$RUN_START" --arg end "$RUN_END" \
    '.items[] | .metadata.name as $app
     | (.status.history // [])[]
     | select((.deployedAt // "") >= $start and (.deployedAt // "") <= $end)
     | "\($app) \(.revision // (.revisions // [] | join(","))) \(.deployedAt)"'
# No output → valid evidence. A row at the candidate hash is a same-revision
# re-sync (identical content) — acceptable. Any other row means a mixed
# environment — reject the run and re-trigger.
```

### rosa-seaplane-internal alignment

**Replaces fast-path step 4 when its quick form is not empty.**

Stage's rosa-seaplane-internal state is pinned via the app-interface `ref:`
field — it does not track main. The pin may reference account infrastructure
(an SSM parameter, a role) that only exists in a newer internal revision,
which would make the promoted terraform fail mid-apply. Compare the applied
ref against internal `main` directly (a date filter can miss never-applied
commits):

```bash
# In the app-interface repository, find the applied (pinned) ref:
grep -rn "ref:" /path/to/app-interface/docs/.../rosa-seaplane-internal*.yml
APPLIED_REF=<that ref>

# Internal commits NOT included in the applied ref:
git -C /path/to/rosa-seaplane-internal fetch origin main
git -C /path/to/rosa-seaplane-internal log --oneline "${APPLIED_REF}..origin/main"
```

Aligned only when the list is empty, or every listed commit is confirmed
irrelevant to the candidate. Anything the candidate's terraform needs is
**not** irrelevant — apply internal first.

### Image pullability

**Applies when the candidate is older than ~2 days** (fast-path condition 1
failed). Green int apps prove the images pulled at soak time, but node image
caches (`pullPolicy: IfNotPresent`) can mask a registry that has since
garbage-collected the digests. Using the enumeration from fast-path step 5,
verify each image — composing the ref by hand is the one manual step (the
values carry registry-less repository names; the registry account comes from
SSM at build time):

```bash
skopeo inspect docker://<registry>/<repository>@<digest> > /dev/null \
  && echo "image OK" || echo "IMAGE MISSING"
```

## Rollback

Revert the promotion PR (pin returns to the previous hash) and merge; the
same pipeline flow converges stage back. The previous hash still exists in
git.

**First promotion:** the "previous pin" is `main` — reverting returns stage
to uncontrolled main tracking, not to a known-good revision. Before the
first promotion, record the currently deployed SHA (on the stage RC
bastion; while stage tracks main this resolves the deployed main HEAD):

```bash
kubectl get application root -n argocd -o json \
  | jq '{current: .status.sync.revision,
         latest: [.status.history[0] | {revision, deployedAt}]}'
```

The first promotion's rollback is then a PR setting `git.revision` to that
SHA. Mind the pin-compatibility guard: a recorded SHA that predates the pin
plumbing will fail the guard — then the options are the `main` fallback
(accepting an uncontrolled window) or promoting a plumbing-containing
candidate.

If a fast rollback is needed before a revert can land, patch the cluster
directly (break-glass; the revert is the audited path). Both objects must
move together, on **every** cluster (RC and MC):

- the `git_revision` annotation — drives the applicationset-generated app
  sources and the values overlays
- the root Application `spec.source.targetRevision` — drives which
  applicationset (and ArgoCD configuration) is served

```bash
# On the stage RC bastion, then repeat on the MC bastion:
kubectl annotate secret local-cluster-identity -n argocd \
  git_revision=<previous-hash> --overwrite
kubectl patch application root -n argocd --type merge \
  -p '{"spec":{"source":{"targetRevision":"<previous-hash>"}}}'
```

The next pipeline execution (for example the one triggered by the merged
revert) re-asserts both values at the pin — the break-glass state is
self-correcting.

Afterwards, post the outcome in `#team-rosa-seaplane`:

```
Rolled back stage to <previous-short-hash>: <reason>.
```

## Multi-region environments (per-region pins)

`git.revision` follows the standard config layering
(`config/defaults.yaml` → `config/<env>/defaults.yaml` →
`config/<env>/<region>.yaml`), so a region can pin independently: set it in
`config/<env>/<region>.yaml` instead of the environment defaults.

- A per-region promotion edits only that region's file and rendered
  `deploy/<env>/<region>/**` diff — it triggers only that region's
  pipelines.
- Run every fast-path step and post-promotion check per region; the root
  Application, annotation, and app revisions are per cluster.
- Keep the environment-wide pin while all regions promote together; move
  pins into per-region files only when the regions diverge.
