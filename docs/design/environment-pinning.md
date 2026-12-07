# Environment Pinning

| Field      | Value                                                           |
| ---------- | --------------------------------------------------------------- |
| Status     | Implemented                                                     |
| Applies to | stage (and future production); int and ephemeral stay on `main` |

## Problem

Every environment tracked `main` HEAD. A push to `main` converges int, stage,
and (in the future) production simultaneously, so stage could not soak a
known-good revision before production advanced, and any main regression hit
all environments at once.

## Design

The source of truth is `git.revision` in `config/<env>/defaults.yaml` on
`main`. The value is either `main` (track HEAD — int and ephemeral) or a
full commit SHA (pinned — stage, production). Promotion is a PR that changes
the value and the rendered `deploy/` output; the environment's pipelines are
triggered by that change through the existing push-trigger file filters.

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

### What is versioned by the pin

| Layer                        | Source                                               |
| ---------------------------- | ---------------------------------------------------- |
| Terraform code and inputs    | pinned SHA                                           |
| ArgoCD (self-management app) | pinned SHA                                           |
| ArgoCD applications (helm)   | pinned SHA                                           |
| Component images             | pinned SHA (image digests live in its `values.yaml`) |
| ECS bootstrap task           | pinned SHA                                           |

### What is main-sourced (control plane)

The CodeBuild buildspecs (`terraform/config/codebuild-*/buildspec-combined.yml`)
and the CodePipeline/CodeBuild definitions themselves. The buildspec is the
pin-resolution point: it reads `pinned_revision` from the pushed commit's
rendered `terraform.json` (the pinned tree's copy carries a stale value),
performs `git checkout`, and only then sources `provision-cluster.sh` — so
every script it invokes runs from the pinned tree. The checkout must stay in
the buildspec: bash reads sourced scripts incrementally, so a checkout inside
`provision-cluster.sh` would swap the executing file under bash's feet.

The `APPLIED_SHA` CodeBuild contract remains
`${CODEBUILD_RESOLVED_SOURCE_VERSION}` (the promotion commit), not the pin,
so the existing CI gate semantics are unchanged.

### Key code locations

| Piece                         | File                                                                       |
| ----------------------------- | -------------------------------------------------------------------------- |
| Pin field (source of truth)   | `config/<env>/defaults.yaml` → `git.revision`                              |
| Render into pipeline inputs   | `config/templates/pipeline-*-inputs/terraform.json.j2` → `pinned_revision` |
| Pin resolution + checkout     | `terraform/config/codebuild-*/buildspec-combined.yml` (main-sourced)       |
| Branch override for bootstrap | `scripts/buildspec/provision-infra-{rc,mc}.sh` (`_REPO_BRANCH`)            |
| Clone-by-SHA in the ECS task  | `terraform/modules/ecs-bootstrap/main.tf`                                  |
| Root Application + annotation | `terraform/modules/ecs-bootstrap/main.tf` (applied every run)              |

## See also

- [Environment Promotion SOP](../sop/environment-promotion.md) — the operational procedure, including pre-promotion gates and post-promotion verification
