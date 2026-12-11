# Environment Promotion (int → stage)

Operational procedure for promoting a rosa-seaplane revision from int to
stage. See [environment pinning design](../design/environment-pinning.md)
for how the mechanism works.

**Operating principle.** Stage is pre-production: a wrong _accept_ costs a
rollback (~30-60 minutes, documented, low blast radius), not a customer
incident. The fast path below covers the common promotion and is what you
should normally run; the [extended evidence](#extended-evidence-and-when-it-applies)
section holds the full checks and states exactly when each one applies.
Every escalation trigger is objective, so a reviewer can still enforce the
process.

## Prerequisites

- `aws` CLI authenticated for the environment accounts, `git`, `kubectl`,
  `jq`, `skopeo`, and a checkout of rosa-seaplane
- Stage pipelines provisioned with **full-clone source artifacts**
  (`OutputArtifactFormat: CODEBUILD_CLONE_REF` in the pipeline definition, see
  [environment pinning design](../design/environment-pinning.md)). The pin
  checkout (`git checkout <pinned_revision>` in the cluster buildspecs) fails
  without it — a bootstrap re-run re-upserts the pipeline definitions when they
  change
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

Everything the fast path needs, in order. Set the candidate once; the
commands below are copy-paste ready:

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
job runs the e2e suite against the standing int environment daily at 04:00
UTC (see [ci/README.md](../../ci/README.md)). Confirm the latest run
**succeeded** and started after the candidate's merge. (The merge time is a
deliberate proxy here: int deploys merges within minutes. The
[nightly attribution](#nightly-attribution) section holds the stricter
deployment-and-window comparison.) If the nightly predates the candidate,
either wait for the next one or trigger it manually (see
[ci/README.md](../../ci/README.md#triggering-the-e2e-job-manually)):

```bash
curl -X POST 'https://gangway-ci.apps.ci.l2s4.p1.openshiftapps.com/v1/executions/' \
  -H 'Authorization: Bearer <token>' \
  -d '{"job_name": "periodic-ci-openshift-online-rosa-seaplane-main-nightly-integration", "job_execution_type": "1"}'
```

### 3. No active alerts on int

A candidate additive soak is only as good as int's current health — if int
is degraded, the soak evidence is void. On the int RC bastion:

```bash
make int-bastion-rc
kubectl -n monitoring port-forward svc/monitoring-alertmanager 9093:9093 &
curl -s http://localhost:9093/api/v2/alerts \
  | jq '[.[] | select(.status.state == "active") | {alert: .labels.alertname, severity: .labels.severity, summary: .annotations.summary}]'
# Expect: []
kill %1
```

(Alerts that fired **and resolved** during the candidate's time on int are
not covered by this query — the [full soak evidence](#full-soak-evidence)
section adds that when it matters.)

### 4. No active alerts on stage

Do not promote into an environment that is already degraded — a firing alert
and a promotion landing together makes the new pin the default suspect. On
the stage RC bastion:

```bash
make stage-bastion-rc
kubectl -n monitoring port-forward svc/monitoring-alertmanager 9093:9093 &
curl -s http://localhost:9093/api/v2/alerts \
  | jq '[.[] | select(.status.state == "active") | {alert: .labels.alertname, severity: .labels.severity, summary: .annotations.summary}]'
# Expect: []. Any active alert → stop, investigate.
kill %1
```

### 5. rosa-seaplane-internal is quiet

Quick form — anything merged since the previous promotion escalates to the
[full alignment check](#rosa-seaplane-internal-alignment):

```bash
git -C /path/to/rosa-seaplane-internal fetch origin main
git -C /path/to/rosa-seaplane-internal log --oneline --since="<previous-promotion-date>" origin/main
# Empty → aligned, nothing to do.
```

### 6. Enumerate what the promotion ships

Doubles as the change summary for the announce step:

```bash
# Konflux-built components (SHA/digest pinned in the tag):
for f in seaplane-api seaplane-operator; do
  git show "${CANDIDATE_HASH}:argocd/config/regional-cluster/${f}/values.yaml" \
    | grep -E "registry:|repository:|tag:"
done

# Operand images — compose the ref from registry + repository + tag. The
# remaining image-bearing values files (grafana, thanos, loki, …) follow the
# same pattern:
for f in kube-applier cloudwatch-exporter monitoring; do
  git show "${CANDIDATE_HASH}:argocd/config/management-cluster/${f}/values.yaml" \
    | grep -E "registry:|repository:|tag:"
done
```

(Fresh candidates are covered by int's soak; the
[image pullability](#image-pullability) check applies only to stale ones.)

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

On the stage RC:

```bash
make stage-bastion-rc

# The root Application must point at the new pin and be Synced/Healthy
kubectl get application root -n argocd \
  -o custom-columns=TARGET:.spec.source.targetRevision,SYNC:.status.sync.status,HEALTH:.status.health.status
# TARGET must equal the new pinned hash

# The cluster-secret annotation must equal the new pin
kubectl get secret local-cluster-identity -n argocd \
  -o jsonpath='{.metadata.annotations.git_revision}{"\n"}'

# Every application must be Synced and Healthy: wrapper apps' `revisions`
# lists (multi-source) correspond to the new pin; wrapper-rendered children's
# singular `revision` equals their component chart pin
kubectl get applications -n argocd -o json \
  | jq '[.items[] | {name: .metadata.name, sync: .status.sync.status,
                     health: .status.health.status,
                     revision: .status.sync.revision,
                     revisions: .status.sync.revisions}]'
```

On the stage MC:

```bash
make stage-bastion-mc
# (same three commands as above)
```

Alternatively, use the SRE UI
([stage ArgoCD](sre-ui-access.md#stage-environment)) and confirm every app
shows Synced/Healthy and the revision matches the pin.

### 11. Post-promotion watch

Stage's alerting already pages on-call on firing alerts (see the
[testing strategy](../design/testing-strategy.md)). **Rely on it for the
first 2 hours after a promotion** instead of manual polling. If an alert
fires, re-check the three health dimensions before deciding on a rollback:

```bash
# Alerts (stage RC bastion) — expect 0:
kubectl -n monitoring port-forward svc/monitoring-alertmanager 9093:9093 &
curl -s http://localhost:9093/api/v2/alerts \
  | jq '[.[] | select(.status.state == "active")] | length'
kill %1
```

```bash
# ArgoCD application health (both clusters) — expect 0 unhealthy rows. A
# kubectl error prints no rows — treat an error message as a failed check,
# never as a count of 0:
kubectl get applications -n argocd --no-headers \
  -o custom-columns=NAME:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status \
  | grep -vc "Synced.*Healthy"
```

```bash
# Hosted cluster availability (stage MC bastion) — every row KAS=True and
# READY=True:
kubectl get hostedclusters -A \
  -o custom-columns='NAME:.metadata.name,VERSION:.status.version.history[0].version,KAS:.status.conditions[?(@.type=="KubeAPIServerAvailable")].status'
kubectl get nodepools -A \
  -o custom-columns='NAME:.metadata.name,READY:.status.conditions[?(@.type=="Ready")].status'
```

**Rollback trigger**: any sustained firing alert attributable to the
promotion, or any application stuck `Progressing`/`Degraded` for more than
15 minutes → run the [rollback](#rollback).

## Extended evidence (and when it applies)

The fast path relaxes each check to its cheapest form that a fresh candidate
justifies. Each subsection below is the full form, with the exact condition
under which it replaces the fast-path step.

### Full soak evidence

**Replaces fast-path conditions 1-3 when the candidate is older than ~2
days, when int showed any instability during its time on main, or when a
promotion is high-risk enough to want exact-tree evidence.**

The candidate must be a commit on `main`, and **int must have run the
candidate's own revision for the soak window**. The current history entry
alone is not evidence: it may be a descendant that superseded the candidate
minutes after the candidate merged, and its timestamps measure the
descendant, not the candidate. The minimum soak is **4 hours** of healthy
history at the candidate revision itself.

On the int RC bastion:

```bash
make int-bastion-rc
```

Confirm int is unpinned, then find the candidate's own history entry (ArgoCD
retains recent revisions; the candidate must appear there):

```bash
kubectl get application root -n argocd \
  -o jsonpath='{.spec.source.targetRevision}{"\n"}'
# → main (int is unpinned; apps track HEAD)

kubectl get application root -n argocd -o json \
  | jq --arg cand "${CANDIDATE_HASH}" '.status.history as $h | .status.sync.revision as $current
        | [$h[] | select(.revision | startswith($cand))
           | {revision, deployedAt, finishedAt, isCurrent: (.revision == $current)}]'
# No row → int never deployed the candidate; stop.
# Soak: for the current entry, now − deployedAt; for a completed entry,
# finishedAt − deployedAt. Require at least 4 hours.
# History entries carry no health field — establish soak health separately:
# the apps check below must be green if the candidate is current, and no
# alert may have fired on int during the soak window — a fired-and-resolved
# alert is invisible to the active-alert queries in the fast path. Query
# int's Prometheus for firing alerts across the window, using the timestamps
# from the history entry above:
```

```bash
# Paste the candidate's deployedAt from the history entry; SOAK_END is "now"
# while the candidate is current — for a completed entry, substitute its
# finishedAt into the SOAK_END date command the same way as SOAK_START:
SOAK_START=$(date -u -d "<deployedAt>" +%Y-%m-%dT%H:%M:%SZ)
SOAK_END=$(date -u +%Y-%m-%dT%H:%M:%SZ)

kubectl -n monitoring port-forward svc/monitoring-prometheus 9090:9090 &
curl -s 'http://localhost:9090/api/v1/query_range' \
  --data-urlencode 'query=max by (alertname) (max_over_time(ALERTS{alertstate="firing"}[5m]))' \
  --data-urlencode "start=${SOAK_START}" \
  --data-urlencode "end=${SOAK_END}" \
  --data-urlencode 'step=120' \
  | jq '[.data.result[] | .metric.alertname] | unique'
# Expect: []. Any alert listed fired during the soak window — the soak does
# not count as healthy; investigate before promoting.
kill %1
```

Confirm every application is Synced and Healthy. Multi-source wrapper apps
report `revisions` (a list, one per source) — the singular `revision` field
is empty for them:

```bash
kubectl get applications -n argocd -o json \
  | jq '[.items[] | {name: .metadata.name, sync: .status.sync.status,
                     health: .status.health.status,
                     revision: .status.sync.revision,
                     revisions: .status.sync.revisions}]'
# ApplicationSet-generated wrapper apps (the rosa-seaplane chart wrappers,
# multi-source): sync=Synced, health=Healthy, and the rosa-seaplane entries
# within `revisions` match the candidate hash (or a descendant — int tracks
# HEAD)
# Wrapper-rendered child applications (e.g. the platform-api, seaplane-operator
# and ecr-creds-sync apps their wrappers create): sync=Synced, health=Healthy,
# and `revision` equals the component chart pin in that candidate's wrapper —
# its own pinned revision, not the rosa-seaplane candidate hash
```

Repeat on the int MC:

```bash
make int-bastion-mc
# (same two commands as above)
```

Optionally confirm the pipeline executions that delivered it (run from a
shell with **int's** central account credentials):

```bash
aws codepipeline list-pipeline-executions --pipeline-name regional-pipeline \
  --max-results 5 \
  --query 'pipelineExecutionSummaries[*].{Status:status,SHA:sourceRevisions[0].revisionId,Start:startTime}'
# The most recent Succeeded execution at (or after) the candidate hash
# confirms the RC pipeline applied it.
```

### Nightly attribution

**Replaces fast-path step 2 when the fast-path shortcut needs substantiating:
the nightly failed while int looked green, a failure must be attributed
precisely, or the only passing nightly is old relative to the candidate.**

1. Confirm the run started **after int deployed the candidate** — the merge
   time is not deployment evidence. Compare the nightly's start timestamp
   against the candidate's `deployedAt` from the history entry in the
   [full soak evidence](#full-soak-evidence) (or the pipeline executions
   below). If the nightly predates the candidate's deployment, wait for the
   next nightly or trigger it manually (fast-path step 2).

2. Confirm **both int clusters were stable on the candidate for the whole
   run** — int tracks `main`, so any merge during the run changed what the
   later test phases exercised. A run that merely _started_ on the candidate
   is not evidence for it: reject the run if any application deployed any
   other revision inside the run window (matches the soak rule):

```bash
export RUN_START=$(date -u -d "<run start time from the Prow job page>" +%Y-%m-%dT%H:%M:%SZ)
export RUN_END=$(date -u -d "<run end time from the Prow job page>" +%Y-%m-%dT%H:%M:%SZ)

# On the int RC bastion, then repeat on the int MC bastion:
kubectl get applications -n argocd -o json \
  | jq -r --arg start "$RUN_START" --arg end "$RUN_END" \
    '.items[] | .metadata.name as $app
     | (.status.history // [])[]
     | select((.deployedAt // "") >= $start and (.deployedAt // "") <= $end)
     | "\($app) \(.revision // (.revisions // [] | join(","))) \(.deployedAt)"'
# No output → nothing deployed mid-run: the nightly is valid evidence for
# the candidate.
# A row whose revision equals the candidate hash is a same-revision re-sync
# (identical content) — acceptable. Any other row means an application moved
# during the run: the suite tested a mixed environment — reject the run and
# re-trigger.
```

### rosa-seaplane-internal alignment

**Replaces fast-path step 5 when its quick form is not empty.**

rosa-seaplane-internal holds the account-level Terraform (AWS accounts, OUs,
SSM parameters like `/infra/image-registry/*`, IAM roles). For stage, its
applied state is pinned via the `ref:` field in the app-interface
terraform-repo YAML — it does **not** track main automatically. A rosa-seaplane
pin may reference account infrastructure (an SSM parameter, a role) that only
exists in a newer rosa-seaplane-internal revision, which would make the
promoted terraform fail mid-apply.

Compare the **applied** ref against internal `main` directly — a date filter
can miss commits that predate the last promotion and were never applied:

```bash
# In the app-interface repository, find the applied (pinned) ref:
grep -rn "ref:" /path/to/app-interface/docs/.../rosa-seaplane-internal*.yml
APPLIED_REF=<that ref>

# Internal commits NOT included in the applied ref:
git -C /path/to/rosa-seaplane-internal fetch origin main
git -C /path/to/rosa-seaplane-internal log --oneline "${APPLIED_REF}..origin/main"
```

Declare alignment only when that list is empty, or when every listed commit
is confirmed irrelevant to the candidate. An SSM parameter, role, or account
the candidate's terraform needs is **not** irrelevant — coordinate applying
internal first before promoting.

### Image pullability

**Applies when the candidate is older than ~2 days** (fast-path condition 1
failed): green int apps prove the images pulled at soak time, but node image
caches (`pullPolicy: IfNotPresent`) can keep applications healthy without
contacting the registry, and tenant registries garbage-collect old digests.

Using the enumeration output from fast-path step 6, verify each image. The
values carry registry-less repository names and the registry account comes
from the candidate's rendered config (resolved from SSM at build time), so
composing the ref by hand is this check's one manual step:

```bash
skopeo inspect docker://<registry>/<repository>@<digest> > /dev/null \
  && echo "image OK" || echo "IMAGE MISSING"
```

## Rollback

Revert the promotion PR (pin returns to the previous hash) and merge; the
same pipeline flow converges stage back. The previous hash still exists in
git.

**First promotion:** the "previous pin" is `main` — reverting the PR returns
stage to uncontrolled main tracking, not to a known-good revision. Before
the first promotion, record the currently deployed SHA:

```bash
# On the stage RC bastion, before opening the promotion PR
# (while stage tracks main, this resolves to the deployed main HEAD):
kubectl get application root -n argocd -o json \
  | jq '{current: .status.sync.revision,
         latest: [.status.history[0] | {revision, deployedAt}]}'
```

The first promotion's rollback is then a PR setting `git.revision` to that
recorded SHA. Mind the pin-compatibility guard: a recorded SHA that predates
the pin plumbing will fail the guard — if the plumbing only just landed, the
rollback options are the `main` fallback (accepting an uncontrolled window)
or promoting a newer candidate containing the plumbing.

If a fast rollback is needed before a revert can land, patching the
cluster directly is the break-glass measure — but the revert is the audited
path. Both objects must move together, on **every** cluster (RC and MC):

- the `git_revision` annotation — drives the applicationset-generated app
  sources and the values overlays
- the root Application `spec.source.targetRevision` — drives which
  applicationset (and ArgoCD configuration) is served

```bash
# On the stage RC bastion (break-glass only), then repeat on the MC bastion:
kubectl annotate secret local-cluster-identity -n argocd \
  git_revision=<previous-hash> --overwrite
kubectl patch application root -n argocd --type merge \
  -p '{"spec":{"source":{"targetRevision":"<previous-hash>"}}}'
```

The next pipeline execution (for example the one triggered by the merged
revert) re-asserts both values at the pin, so the break-glass state is
self-correcting.

After a rollback, post the outcome in `#team-rosa-seaplane`:

```
Rolled back stage to <previous-short-hash>: <reason>.
```

## Multi-region environments (per-region pins)

`git.revision` follows the standard config layering
(`config/defaults.yaml` → `config/<env>/defaults.yaml` →
`config/<env>/<region>.yaml`), so a region can pin independently of the rest
of the environment: set `git.revision` in `config/<env>/<region>.yaml` instead
of the environment defaults.

- A per-region promotion edits only that region's file (and its rendered
  `deploy/<env>/<region>/**` diff) and therefore triggers only that region's
  pipelines; other regions stay on their pins.
- Run every fast-path step and every post-promotion check per region being
  promoted; the root Application, cluster-secret annotation, and app
  revisions are per cluster.
- Keep a single environment-wide pin (`config/<env>/defaults.yaml`) when all
  regions promote together; move pins into per-region files only when the
  regions actually diverge.
