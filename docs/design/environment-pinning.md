# Environment Pinning

| Field      | Value                                                                                |
| ---------- | ------------------------------------------------------------------------------------ |
| Status     | Implemented                                                                          |
| Applies to | stage (after its first promotion; ships on `main`); int and ephemeral stay on `main` |

## Problem

Every environment tracked `main` HEAD. A push to `main` converges int, stage,
and (in the future) production simultaneously, so stage could not soak a
known-good revision before production advanced, and any main regression hit
all environments at once.

## Alternatives Considered

1. **SSM Parameter as the source of truth**: a per-environment AWS SSM
   parameter holding the pinned revision, written by the promotion job and
   read by the buildspecs and pipelines at run time; CloudTrail and
   parameter version history provide the audit trail.
2. **Branch tracking**: each pinned environment follows a dedicated
   long-lived branch; promotion moves that branch's ref to the promoted
   commit, and the existing CodeStar push triggers pick the move up.
3. **Configuration on `main` (chosen)**: `git.revision` in the rendered
   config, promoted via PR; the pin, its rendered output, and its history
   travel through the repository like any other change.

## Design Rationale

- **Justification**: with the pin in `config/`, a single git view answers
  "which revision is stage running and why" — the pin, the rendered `deploy/`
  output, and the promotion PRs' history are all reviewable in the
  repository, and the existing push-trigger file filters drive promotion
  with no new trigger machinery.
- **Comparison**: the **SSM Parameter** alternative was discarded because it
  introduces a source of truth independent of the git repository — checking
  which revision is pinned requires AWS account access instead of a git log,
  and the parameter value can desynchronize from the revision history
  tracked in git, leaving two records to reconcile. **Branch tracking** was
  discarded because it cannot pin per region without creating one branch per
  region — a grid that multiplies into too many branches to manage
  reasonably, whereas the same capability is a one-line override in the
  config hierarchy (`config/<env>/<region>.yaml`).

## Design

The source of truth is `git.revision` in `config/<env>/defaults.yaml` on
`main`. The value is either `main` (track HEAD — int and ephemeral, and
stage until its first promotion) or a full commit SHA (pinned — stage after
its first promotion, and production). Promotion is a PR that changes the
value and the rendered `deploy/` output; the environment's pipelines are
triggered by that change through the existing push-trigger file filters.

Stage ships with `revision: main`, so merging this design does not change
stage's behavior: it keeps tracking `main` until the first promotion PR sets
a SHA, and from then on converges only through promotions.

`git.revision` follows the standard config layering
(`config/defaults.yaml` → `config/<env>/defaults.yaml` →
`config/<env>/<region>.yaml`), so a **region can pin independently**: setting
the value in `config/<env>/<region>.yaml` gives that region its own pin,
consumed only by that region's pipelines and clusters. Nothing else changes —
the pin resolution is path-scoped per region (and per MC) in the buildspecs.

### Flow

```mermaid
flowchart TD
    A["Promotion PR: config/stage/defaults.yaml<br/>git.revision: sha-A → sha-B + make render"] --> B["Merge to main"]
    B --> C{"Push trigger: stage watched paths changed?<br/>(pipeline-*-inputs/**, argocd-bootstrap-*)" }
    C -- yes --> D["Stage RC + MC pipelines fire"]
    C -- "no (int paths only)" --> E["Int pipelines only; stage idle"]
    D --> F["Buildspec (MAIN-SOURCED):<br/>resolve pinned_revision, git checkout sha-B"]
    F --> G["provision-cluster.sh + terraform + values<br/>from the pinned tree (sha-B)"]
    G --> H["ECS bootstrap at REPOSITORY_BRANCH = sha-B:<br/>root Application targetRevision = sha-B,<br/>git_revision annotation = sha-B"]
    H --> I["ArgoCD apps sync argocd/config from sha-B<br/>ArgoCD itself via shared/argocd self-management"]
```

### Known limitation — applicationset bake is stale at the pinned tree

The applicationset served to clusters comes from the pinned tree (root
Application `targetRevision`), but it is rendered at each commit's merge time
— when the pin still held the **previous** SHA. The render-time bake in
`config/templates/argocd-bootstrap/applicationset.yaml.j2` carries two
different kinds of content, with different consequences after a promotion:

- **Per-app helm values, baked into the applicationset**
  (`spec.template.spec.sources[0].helm.valuesObject`): the rendered
  application configuration from
  `deploy/<env>/<region>/argocd-values-<cluster_type>.yaml`. At the pinned
  tree these are the **candidate's** values — rendered when the candidate
  merged, delivered to the cluster with the applicationset itself. This is
  the intended behavior: application configuration does not drift past the
  pin. The same overlays are also read at sync time via the
  `$values/deploy/.../argocd-values-<cluster_type>.yaml` valueFile from the
  `git_revision` annotation revision, so after a promotion the two channels
  agree on the candidate.
- **Chart target revisions** (`sources[].targetRevision`, the git-generator
  revision, and `valuesObject.global.git_revision`): baked to the pin value
  that was current at the candidate's merge time — the _previous_ pin. This
  part is a defect: from the second promotion onward the apps' chart sources
  stay one-or-more promotions behind while their values move to the new pin,
  and the SOP's post-promotion app-revision check fails.

Planned fix: make the chart revisions annotation-driven (drop the
targetRevision conditionals, keep the baked values — they are the delivery
mechanism for the candidate's configuration); the annotation is already
stamped at the current pin on every run, and with the bake gone every repo
read above resolves to the current pin. The infrastructure layer (terraform,
root Application, annotation, the bootstrap task's ArgoCD install) is not
affected — with one consequence until the fix lands: the self-management
application generated for `argocd/config/shared/argocd` also reads its chart
at the baked targetRevision, so between pipeline runs ArgoCD's own
configuration converges back to the previous pin (selfHeal reverts the
bootstrap task's freshly installed version).

### What is versioned by the pin

| Layer                                                          | Source                                               |
| -------------------------------------------------------------- | ---------------------------------------------------- |
| Terraform code and inputs                                      | pinned SHA                                           |
| ArgoCD (self-management app)                                   | pinned SHA                                           |
| ArgoCD applications (helm)                                     | pinned SHA                                           |
| App values (applicationset `valuesObject`, `$values` overlays) | pinned SHA (rendered at the candidate's merge time)  |
| Component images                                               | pinned SHA (image digests live in its `values.yaml`) |
| ECS bootstrap task                                             | pinned SHA                                           |

### What is main-sourced (control plane)

The CodeBuild buildspecs (`terraform/config/codebuild-*/buildspec-combined.yml`)
and the CodePipeline/CodeBuild definitions themselves. The buildspec is the
pin-resolution point: it reads `pinned_revision` from the pushed commit's
rendered `terraform.json` (the pinned tree's copy carries a stale value),
performs `git checkout`, and only then sources `provision-cluster.sh` — so
every script it invokes runs from the pinned tree. The checkout must stay in
the buildspec: bash reads sourced scripts incrementally, so a checkout inside
`provision-cluster.sh` would swap the executing file under bash's feet.

The checkout needs git metadata, which the default pipeline ZIP artifact does
not carry: the pipeline source actions set
`OutputArtifactFormat: CODEBUILD_CLONE_REF` (full clone) and the RC/MC
CodeBuild roles hold `codestar-connections:UseConnection` on the shared
connection (`terraform/config/central-account-bootstrap`).

Because the sourced provisioning scripts come from the pinned tree, the
pinned tree must itself contain the pin plumbing. The main-sourced buildspec
enforces this with a pin-compatibility guard after the checkout: it refuses
to run a candidate whose provisioning scripts predate `PINNED_REVISION`
propagation. Promoting such a candidate would apply terraform from the pin
while the ECS bootstrap tracks the pipeline branch — a partial promotion —
so the guard fails the build loudly instead.

The unpinned sentinel works everywhere: when `pinned_revision` renders as
`main`, the buildspec skips the checkout and the provisioning scripts fall
back to `REPOSITORY_BRANCH` — `main` for standing environments, the
ephemeral branch for ephemeral pipelines — so int and ephemeral keep their
current tracking behavior.

The `APPLIED_SHA` CodeBuild contract remains
`${CODEBUILD_RESOLVED_SOURCE_VERSION}` (the promotion commit), not the pin,
so the existing CI gate semantics are unchanged.

### Key code locations

| Piece                         | File                                                                       |
| ----------------------------- | -------------------------------------------------------------------------- |
| Pin field (source of truth)   | `config/<env>/defaults.yaml` → `git.revision`                              |
| Render into pipeline inputs   | `config/templates/pipeline-*-inputs/terraform.json.j2` → `pinned_revision` |
| Pin resolution + checkout     | `terraform/config/codebuild-*/buildspec-combined.yml` (main-sourced)       |
| Full-clone source artifacts   | `scripts/provision-cluster-resources.sh` (`generate_pipeline_spec`)        |
| Branch override for bootstrap | `scripts/buildspec/provision-infra-{rc,mc}.sh` (`_REPO_BRANCH`)            |
| Clone-by-SHA in the ECS task  | `terraform/modules/ecs-bootstrap/main.tf`                                  |
| Root Application + annotation | `terraform/modules/ecs-bootstrap/main.tf` (applied every run)              |

## See also

- [Environment Promotion SOP](../sop/environment-promotion.md) — the operational procedure, including pre-promotion gates and post-promotion verification
