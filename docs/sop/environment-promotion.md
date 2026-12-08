# Promote to the Stage Environment

Promote a tested revision from integration to stage by merging a pull request
into the `stage` branch. The merge is the promotion decision: the push
triggers the stage cluster pipelines, which converge infrastructure and
applications to the new revision. Between promotions, stage stays frozen at
its current revision while main advances freely.

This procedure assumes the environment uses the
[current per-cluster CodePipeline architecture](../design/codepipeline-cluster-lifecycle.md).

## How stage is pinned

Stage tracks the `stage` branch instead of `main`
(`git.branch: stage` in `config/stage/defaults.yaml`):

- The stage RC and MC CodePipelines use a CodeStar connection with a push
  trigger filtered on the `stage` branch and each cluster's watched file paths.
- The ArgoCD root Application and the bootstrap ApplicationSet use
  `targetRevision: stage`, so applications sync the `stage` branch tip.
- All environment definitions — Terraform code, rendered configuration, and
  the component image pins that live in the repository tree
  (`argocd/config/**/values.yaml`) — come from the single merged commit, so
  stage never runs a mixed-version configuration.

Deployment itself is progressive, not atomic: the RC and MC pipelines run as
independent executions, Terraform applies progressively, and ArgoCD syncs
applications asynchronously. Stage **converges** to the new revision rather
than switching to it in one step. See [failure modes](#failure-modes) for the
consequences.

```mermaid
flowchart TD
    MAIN["main<br/>(advances freely)"] -->|"gates pass"| PR["Promotion PR<br/>base: stage, head: candidate SHA"]
    PR -->|"review + merge (--no-ff)"| STAGE["stage branch<br/>new HEAD = merge commit"]
    STAGE -->|"push event"| TRIGGER["CodeStar push trigger<br/>(branch + file path filters)"]
    TRIGGER --> RC["RC pipeline<br/>terraform apply + ArgoCD bootstrap"]
    TRIGGER --> MC["MC pipeline<br/>terraform apply + ArgoCD bootstrap"]
    RC --> ARGO["ArgoCD converges apps<br/>to stage HEAD"]
    MC --> ARGO
```

A promotion that touches no watched file paths (for example a docs-only
change) does not trigger the pipelines. That is by design: nothing
infrastructure-relevant changed, and ArgoCD converges harmlessly on its next
refresh.

## Merge method

The `stage` branch must be configured to allow only **merge commits** (the
`--no-ff` "Create a merge commit" method).

With merge commits, `git log --first-parent origin/stage` enumerates the
promotions, and each promoted main commit keeps its original SHA.

One consequence of this choice: the stage HEAD after a promotion is a merge
commit that exists only on `stage`, never on `main`. A later main commit can
never descend from it, so ancestry checks against promotions must use the
**last promoted main commit** (`git merge-base origin/stage origin/main`), not
the stage HEAD (see the forward-only gate below).

## Gates

All gates are verified by the person opening the promotion PR and documented
in the PR message (see the template below). Reviewers approve the PR with the
same review process as any other pull request.

### Candidate gates — is the revision fit to promote?

1. **On main.** The candidate commit is merged to
   `openshift-online/rosa-seaplane` main and main CI was green at that SHA.
   Never promote an unmerged feature branch.
2. **Soak.** The candidate SHA has been deployed to integration and green
   there for **4 hours**, and the latest **nightly-integration** run and
   **all e2e suites** covering it succeeded. Evidence links go in the PR
   message (the chai-bot daily CI report collects these).
3. **Ref-forward-only.** The `stage` ref only ever advances: GitHub merges are
   fast-forward ref updates and force pushes are blocked by branch
   protection. The candidate must descend from the last promoted main commit:

   ```bash
   git merge-base --is-ancestor "$(git merge-base origin/stage origin/main)" "$CANDIDATE"
   ```

   Content may move backward only through revert pull requests — the designed
   rollback path. This gate is a reviewed convention, not a structural
   guarantee: branch protection cannot restrict a PR to carrying only main
   commits, so reviewers verify the PR brings main history and nothing else.

### Environment-state gates — is stage ready to receive it?

4. **Stage health.** Stage ArgoCD applications are Healthy and Synced, with
   no firing critical alerts or error-budget burn. Do not promote on top of
   an incident.
5. **Pipelines idle.** No `InProgress` or `Queued` executions on the stage
   RC and MC pipelines. The pipelines run in `SUPERSEDED` mode, so merging
   mid-flight would cancel an in-flight apply; this gate makes that a
   deliberate decision instead of an accident.
6. **Internal ref alignment.** If the candidate depends on a
   `rosa-seaplane-internal` account-terraform ref bump, that ref is aligned
   before merging. Rare and manual — a checklist entry, not automation.

### PR mechanics — enforced by branch protection

7. **Branch protection on `stage`.** Pull requests only, no direct pushes,
   with the repository's normal approval requirements.
8. **Merge method.** Merge commits only (see above).

## Procedure

### Step 1: One-time setup

Create the branch (first promotion only):

```bash
git push origin origin/main:refs/heads/stage
```

or, to start stage at the revision it currently runs (recommended — the first
promotion is then not also an implicit rollout), at that SHA instead of
`origin/main`.

Configure branch protection on `stage` in GitHub: require pull requests,
normal approvals, merge commits only.

### Step 2: Pre-flight — verify the gates

Collect the evidence for the PR message:

```bash
CANDIDATE=<sha>   # the main commit being promoted
git fetch origin stage main

# Gate 3 (ref-forward-only): the candidate must descend from the last
# promoted main commit (the newest commit shared by stage and main):
LAST_PROMOTED=$(git merge-base origin/stage origin/main)
git log --oneline -1 "$LAST_PROMOTED"
git merge-base --is-ancestor "$LAST_PROMOTED" "$CANDIDATE" && echo forward-only OK
```

Verify gates 1, 2, 4, 5, 6 from their consoles/reports (CI, chai-bot daily
report, ArgoCD, CodePipeline, app-interface).

### Step 3: Open the promotion PR

Create a promotion branch at the candidate SHA so the PR head does not move
while main advances:

```bash
git push origin "$CANDIDATE":refs/heads/promote/"${CANDIDATE:0:8}"
```

Open a PR with **base `stage`** and head `promote/<short-sha>`, using the PR
message template below. Fill in every gate result with evidence links — the
PR message is the promotion record.

### Step 4: Review and merge

Review follows the repository's normal approval process. Reviewers check the
gate evidence and confirm the PR brings only main history, not just the diff.
Merge with **Create a merge commit**.

### Step 5: Verify the promotion

This is the promotion's commit point — the merge only starts the convergence.

1. The merge push triggers the stage RC and MC pipelines (if watched paths
   changed). Watch both executions complete.
2. Confirm `APPLIED=true` and `APPLIED_SHA` equals the new `stage` HEAD (the
   merge commit SHA) in the CodeBuild logs.
3. Confirm ArgoCD converged: the root Application and ApplicationSet
   `targetRevision` is `stage`, and applications report Synced/Healthy at the
   new revision.

## Failure modes

Convergence is progressive, so a promotion can fail partway. Distinguish the
two cases:

- **A pipeline execution failed (the revision is fine).** Stage is partially
  promoted — for example RC applied the new revision while MC did not. Retry
  the failed execution at the same revision; Terraform continues from its
  recorded state and ArgoCD finishes syncing. Do not roll back for a
  transient execution failure.
- **The revision itself is bad.** Revert the promotion (see below). The same
  progressive convergence applies in reverse.

A second merge while an execution is in flight supersedes it (`SUPERSEDED`
execution mode), cancelling the in-flight apply mid-run. Gate 5 exists to
prevent this happening by accident; if you deliberately promote again while
an execution runs, expect the earlier execution to stop.

## Rollback

Rollback is a **revert pull request onto `stage`**: revert the promotion
merge commit (GitHub's Revert button on the promotion PR works), review, and
merge. The same pipeline flow converges stage back — Terraform plans the
reverse diff, and ArgoCD syncs the previous tree. The old revision still
exists in git; nothing is lost.

After a rollback, promoting the same changes again requires a
**revert-of-the-revert on main first**: the revert commits on stage undo
exactly the diffs the next candidate still carries, so the promotion PR will
conflict otherwise. Resolve conflicts by taking main's side only after main
has re-landed the changes.

**Break-glass:** during an incident, an authorized SRE may push a revert
commit directly to `stage` without a PR. File the revert PR immediately after
as the record, and note the break-glass use in it.

## Promotion PR message template

```markdown
## Promotion: integration → stage

Target revision: `<full sha>` (<subject>)

### Gate results

- [ ] Candidate merged on main; main CI green at this SHA — evidence: <link>
- [ ] Soak: 4h green on integration at this SHA — evidence: <link>
- [ ] nightly-integration succeeded — evidence: <link>
- [ ] All e2e suites succeeded — evidence: <links>
- [ ] Forward-only: candidate descends from the last promoted main commit `<sha>`
- [ ] PR brings only main history (no extra or hand-written commits)
- [ ] Stage healthy: apps Synced/Healthy, no critical alerts or error-budget burn
- [ ] Stage pipelines idle (no InProgress/Queued executions)
- [ ] rosa-seaplane-internal ref aligned (or N/A)

### Notes

<What this promotion delivers: component image bumps, configuration changes,
notable commits.>
```
