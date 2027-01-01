# rosa-seaplane

For the full architecture overview, see [docs/README.md](docs/README.md).

## PR Dashboard

A [PR dashboard](https://openshift-online.github.io/rosa-seaplane/pr-dashboard) shows open PRs across all platform repositories, grouped by label (`ready-for-human-review`, `discussion-needed`, or `needs-ok-to-test`) and source (bot PRs). An **IC Tasks** panel at the top surfaces actionable items at a glance: ready-for-human-review PRs missing assigned reviewers, and bot PRs awaiting `/ok-to-test`. It refreshes automatically every 10 minutes via GitHub Actions.

To preview locally: `./dashboard/fetch-data.sh && python3 -m http.server -d dashboard 8080`

## C4 Model

An interactive [C4 model](https://openshift-online.github.io/rosa-seaplane/c4-model) of the ROSA
Seaplane architecture (System Context, Container, and Component views) is published alongside the
PR dashboard. See [docs/design/c4/README.md](docs/design/c4/README.md) for how it's authored and
rendered.

## Repository Structure

```
rosa-seaplane/
├── argocd/
│   └── config/                       # Live Helm chart configurations
│       ├── management-cluster/       # Management cluster application templates
│       ├── regional-cluster/         # Regional cluster application templates
│       └── shared/                   # Shared configurations (ArgoCD, etc.)
├── ci/                               # CI automation (e2e tests)
├── config/                           # Environment/region config and templates (incl. ApplicationSet)
├── dashboard/                        # PR dashboard
├── deploy/                           # Per-environment deployment configs (rendered from config/)
├── docs/                             # Architecture, design decisions, guides and SOPs
├── hack/                             # Developer utility scripts
├── scripts/                          # Dev and pipeline scripts
└── terraform/
    ├── config/                       # Terraform root configurations
    └── modules/                      # Reusable Terraform modules
```

## Getting Started

### Pipeline-Based Provisioning (CI/CD)

This is the standard way to provision a region. A central AWS account hosts CodePipelines that automatically provision Regional and Management Clusters when configuration is committed to Git.

See [Provision a New Environment](docs/environment-provisioning.md) for the full walkthrough.

### Ephemeral Dev Environments

For local development and testing, use the ephemeral workflow to provision a short-lived environment in a shared dev account. See [Provisioning a Development Environment](docs/development-environment.md) for a quick-start guide, or run `make help` for all available targets.

### Local Platform API console

Check out [rosa-seaplane-api](https://github.com/openshift-online/rosa-seaplane-api) alongside this repository, or set `SEAPLANE_API_DIR` to an API checkout containing `hack/openapi-ui`.

All three launchers require a trusted ROSA CLI from the [`seaplane-v2` branch](https://github.com/openshift/rosa/tree/seaplane-v2). They use `ROSA_CLI_BIN` if set, otherwise the first `rosa` on `PATH`. If you need a build, run these commands from the root of `rosa-seaplane` in the same shell you use to launch the console.

```bash
git clone --branch seaplane-v2 --single-branch https://github.com/openshift/rosa.git ../rosa
make -C ../rosa rosa
export ROSA_CLI_BIN="$PWD/../rosa/rosa"
```

The version number alone doesn't identify a Seaplane build. Before AWS setup, the launcher runs `create kubeconfig --seaplane-url=https://example.invalid --help` with the selected CLI. It requires a successful exit and help for `rosa create kubeconfig`. If the executable is missing or the check fails, the launcher stops without trying another binary.

Run `make int-openapi-ui`, `make stage-openapi-ui` or `make ephemeral-openapi-ui ID=1234` from this repository. See [Explore the Platform API locally](docs/development-environment.md#explore-the-platform-api-locally) for prerequisites, environment selection and using your own AWS account.

### Hosted clusters

For integration or staging, follow the [ROSA Seaplane HCP quick start](docs/staging-hosted-cluster.md). For developer provisioning, including ephemeral environments, see [Provision a Hosted Cluster](docs/hostedcluster-provisioning.md).

## CI

Comment `/test on-demand-e2e` on a PR to test the change in an ephemeral environment. See [scheduled jobs and Prow results](ci/README.md#nightly-coverage), [run a nightly](ci/README.md#triggering-the-e2e-job-manually), or [add pre-merge tests to a component repo](ci/adding-component-pre-merge.md).
