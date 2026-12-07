# Environment Promotion (int → stage)

Operational procedure for promoting a rosa-seaplane revision from int to
stage. See [environment pinning design](../design/environment-pinning.md)
for how the mechanism works.

## Prerequisites

- `aws` CLI authenticated for the environment accounts, `git`, `kubectl`,
  `jq`, `skopeo`, and a checkout of rosa-seaplane
- Access to the SRE UI (see [SRE UI Access](sre-ui-access.md)) or the
  bastions (`make int-bastion-rc`, `make stage-bastion-rc`, and the `-mc`
  variants)

## Pre-promotion gates

### Gate 1 — int has been running the candidate hash for several hours

The candidate must be a commit on `main`. Determine when int started running
it, and require a minimum soak (default: at least 4 hours of ArgoCD history
at that revision with healthy applications).

On the int RC bastion:

```bash
make int-bastion-rc
```

Check which revision the root Application syncs and when that sync happened:

```bash
kubectl get application root -n argocd \
  -o jsonpath='{.spec.source.targetRevision}{"\n"}'
# → main (int is unpinned; apps track HEAD)

kubectl get application root -n argocd -o json \
  | jq '.status.history[0] | {revision, startedAt, finishedAt, health: .health.status}'
# revision must be the candidate hash (or a descendant); startedAt is when
# int last synced. Subtract startedAt from now to get the soak time.
```

Confirm every application is Synced and Healthy at that revision:

```bash
kubectl get applications -n argocd \
  -o custom-columns=NAME:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status,REVISION:.status.sync.revision
# Every row: SYNC=Synced, HEALTH=Healthy, REVISION=<candidate hash>
```

Repeat on the int MC:

```bash
make int-bastion-mc
# (same two commands as above)
```

Optionally confirm the pipeline executions that delivered it (run from a
shell with the central/pipeline account credentials):

```bash
aws codepipeline list-pipeline-executions --pipeline-name regional-pipeline \
  --max-results 5 \
  --query 'pipelineExecutionSummaries[*].{Status:status,SHA:sourceRevisions[0].revisionId,Start:startTime}'
# The most recent Succeeded execution at (or after) the candidate hash
# confirms the RC pipeline applied it.
```

### Gate 2 — e2e passed on int

The [nightly-integration](https://prow.ci.openshift.org/job-history/gs/test-platform-results/logs/periodic-ci-openshift-online-rosa-seaplane-main-nightly-integration)
job runs the e2e suite against the standing int environment daily at 04:00
UTC (see [ci/README.md](../../ci/README.md)).

1. Open the job history link above; confirm the latest run **succeeded**.
2. Confirm the run started **after** the candidate hash landed on main:

```bash
git log -1 --format='%ci %h' <candidate-hash>
# Compare with the job's start timestamp. If the nightly predates the
# candidate, either wait for the next nightly or trigger it manually:
```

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

Check whether anything merged to rosa-seaplane-internal since the previous
stage promotion:

```bash
git -C /path/to/rosa-seaplane-internal fetch origin main
git -C /path/to/rosa-seaplane-internal log --oneline <previous-promotion-date>..origin/main
# Empty → aligned, nothing to do.
```

If there are commits, check the app-interface `ref:` for the
rosa-seaplane-internal terraform-repo includes them (or coordinate applying
them first):

```bash
# In the app-interface repository, find the pinned ref:
grep -rn "ref:" /path/to/app-interface/docs/.../rosa-seaplane-internal*.yml
# Compare with the newest commit from the log above.
```

### Gate 5 — component images in the pinned tree are pullable

The pinned hash's `values.yaml` files carry component image digests. Verify
each digest resolves in its registry before promoting.

```bash
git show <candidate-hash>:argocd/config/regional-cluster/seaplane-api/values.yaml \
  | grep -E "repository:|tag:"
# Repeat for other components, e.g.:
for f in seaplane-operator hyperfleet hcp-slots; do
  git show <candidate-hash>:argocd/config/management-cluster/${f}/values.yaml \
    | grep -E "repository:|tag:"
done

# Verify a digest is pullable (works for both ECR and Quay URIs):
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
4. Watch the pipelines (central account):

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

# Every application must be Synced and Healthy
kubectl get applications -n argocd \
  -o custom-columns=NAME:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status,REVISION:.status.sync.revision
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
kubectl get applications -n argocd \
  -o custom-columns=NAME:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status \
  | grep -vc "Synced.*Healthy"
# Expect: 0 (every row Synced and Healthy)
```

3. **Hosted cluster availability** (on the stage MC):

```bash
kubectl get hostedclusters -A \
  -o custom-columns=NAME:.metadata.name,VERSION:.status.version.history[0].version,KAS:.status.conditions[?(@.type=="KubeAPIServerAvailable")].status
# Every row: KAS=True

kubectl get nodepools -A \
  -o custom-columns=NAME:.metadata.name,READY:.status.conditions[?(@.type=="Ready")].status
# Every row: READY=True
```

**Rollback trigger**: any sustained firing alert attributable to the
promotion, or any application stuck `Progressing`/`Degraded` for more than
15 minutes → run the rollback below.

## Rollback

Revert the promotion PR (pin returns to the previous hash) and merge; the
same pipeline flow converges stage back. The previous hash still exists in
git. If a fast rollback is needed before a revert can land, the
`git_revision` annotation can be patched directly on the cluster secrets as
a break-glass measure — but the revert is the audited path.

```bash
# On the stage RC bastion (break-glass only):
kubectl annotate secret local-cluster-identity -n argocd \
  git_revision=<previous-hash> --overwrite
```

After a rollback, post the outcome in `#team-rosa-seaplane`:

```
Rolled back stage to <previous-short-hash>: <reason>.
```
