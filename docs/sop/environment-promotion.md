# Environment Promotion (int → stage)

Operational procedure for promoting a rosa-seaplane revision from int to
stage. See [environment pinning design](../design/environment-pinning.md)
for how the mechanism works.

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

## Pre-promotion gates

### Gate 1 — int has been running the candidate hash for several hours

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
  | jq '.status.history as $h | .status.sync.revision as $current
        | [$h[] | select(.revision | startswith("<candidate-short-hash>"))
           | {revision, deployedAt, finishedAt, isCurrent: (.revision == $current)}]'
# No row → int never deployed the candidate; stop.
# Soak: for the current entry, now − deployedAt; for a completed entry,
# finishedAt − deployedAt. Require at least 4 hours.
# History entries carry no health field — establish health separately: the
# apps check below must be green if the candidate is current, and the soak
# window must have been alert-quiet (Gate 3's query against alert history).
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

### Gate 2 — e2e passed on int

The [nightly-integration](https://prow.ci.openshift.org/job-history/gs/test-platform-results-public/logs/periodic-ci-openshift-online-rosa-seaplane-main-nightly-integration)
job runs the e2e suite against the standing int environment daily at 04:00
UTC (see [ci/README.md](../../ci/README.md)).

1. Open the job history link above; confirm the latest run **succeeded**.
2. Confirm the run started **after int had the candidate deployed** — the
   merge time is not deployment evidence. Compare the nightly's start
   timestamp against the candidate's `startedAt` from Gate 1 (or the
   pipeline executions below). If the nightly predates the candidate's
   deployment, either wait for the next nightly or trigger it manually:

Manual trigger (see [ci/README.md](../../ci/README.md#triggering)):

```bash
curl -X POST 'https://gangway-ci.apps.ci.l2s4.p1.openshiftapps.com/v1/executions/' \
  -H 'Authorization: Bearer <token>' \
  -d '{"job_name": "periodic-ci-openshift-online-rosa-seaplane-main-nightly-integration", "job_execution_type": "1"}'
```

Wait for the run to complete and confirm it succeeded before continuing.

### Gate 3 — no active alerts on stage

Do not promote into an environment that is already degraded — a firing alert
and a promotion landing together makes the new pin the default suspect.

On the stage RC bastion, query AlertManager for active alerts:

```bash
make stage-bastion-rc

kubectl -n monitoring port-forward svc/monitoring-alertmanager 9093:9093 &
curl -s http://localhost:9093/api/v2/alerts \
  | jq '[.[] | select(.status.state == "active") | {alert: .labels.alertname, severity: .labels.severity, summary: .annotations.summary}]'
# Expect: []. Any active alert → stop, investigate, and re-run this gate.
kill %1
```

### Gate 4 — rosa-seaplane-internal is aligned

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

### Gate 5 — component images in the pinned tree are pullable

The pinned hash's `values.yaml` files carry component image digests. Verify
each digest resolves in its registry before promoting. Set the candidate once;
the commands below are copy-paste ready:

```bash
export CANDIDATE_HASH=<candidate-hash>   # the commit being promoted

# Konflux-built components (SHA/digest pinned):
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

Verify each digest is pullable — the one step that cannot be scripted,
because the values carry registry-less repository names and the registry
account comes from the candidate's rendered config (resolved from SSM at
build time). Compose the ref from the output above:

```bash
skopeo inspect docker://<repository>@<digest> > /dev/null \
  && echo "image OK" || echo "IMAGE MISSING"
```

### Announce the promotion

Post in `#team-rosa-seaplane` before merging so on-call knows stage is about
to converge:

```
Promoting stage to <short-hash> (<one-line summary of what it contains>).
Int soak: <N>h, e2e green, no active alerts. Pipelines will run ~30m.
```

## Promote

1. Verify the candidate is on `main`:

```bash
git fetch origin main
git merge-base --is-ancestor <candidate-hash> origin/main && echo "on main"
```

2. Create the promotion PR:

```bash
git checkout -b promote-stage-<short-hash> origin/main
# Edit config/stage/defaults.yaml: git.revision: <candidate-hash>
make render   # regenerates deploy/stage/** with pinned_revision
git add config/stage/ deploy/stage/
git commit -m "promote stage to <short-hash>"
```

3. Open the PR, get review, merge. The rendered diff under
   `deploy/stage/**` triggers the stage RC and MC pipelines automatically.
4. Watch the pipelines (stage's central account):

```bash
aws codepipeline list-pipeline-executions --pipeline-name regional-pipeline --max-results 3
aws codepipeline list-pipeline-executions --pipeline-name mc01-pipeline --max-results 3
# Wait for both to report Succeeded
```

## Post-promotion verification

### ArgoCD has synced the applications on the RC and MC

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

## Post-promotion soak watch

Monitor stage for **2 hours** after the promotion completes. Re-run these
checks at least every 30 minutes; all three must stay green.

1. **Alerts** (same query as Gate 3):

```bash
make stage-bastion-rc
kubectl -n monitoring port-forward svc/monitoring-alertmanager 9093:9093 &
curl -s http://localhost:9093/api/v2/alerts \
  | jq '[.[] | select(.status.state == "active")] | length'
# Expect: 0
kill %1
```

2. **ArgoCD application health** (both clusters):

```bash
kubectl get applications -n argocd --no-headers \
  -o custom-columns=NAME:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status \
  | grep -vc "Synced.*Healthy"
# Expect: 0 (every row Synced and Healthy). A kubectl error prints no rows —
# treat an error message as a failed check, never as a count of 0.
```

3. **Hosted cluster availability** (on the stage MC):

```bash
kubectl get hostedclusters -A \
  -o custom-columns='NAME:.metadata.name,VERSION:.status.version.history[0].version,KAS:.status.conditions[?(@.type=="KubeAPIServerAvailable")].status'
# Every row: KAS=True

kubectl get nodepools -A \
  -o custom-columns='NAME:.metadata.name,READY:.status.conditions[?(@.type=="Ready")].status'
# Every row: READY=True
```

**Rollback trigger**: any sustained firing alert attributable to the
promotion, or any application stuck `Progressing`/`Degraded` for more than
15 minutes → run the rollback below.

## Rollback

Revert the promotion PR (pin returns to the previous hash) and merge; the
same pipeline flow converges stage back. The previous hash still exists in
git.

**First promotion:** the "previous pin" is `main` — reverting the PR returns
stage to uncontrolled main tracking, not to a known-good revision. Before
the first promotion, record the currently deployed SHA:

```bash
# On the stage RC bastion, before opening the promotion PR
# (while staged tracks main, this resolves to the deployed main HEAD):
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
- Run every gate and every post-promotion check per region being promoted;
  the root Application, cluster-secret annotation, and app revisions are per
  cluster.
- Keep a single environment-wide pin (`config/<env>/defaults.yaml`) when all
  regions promote together; move pins into per-region files only when the
  regions actually diverge.
