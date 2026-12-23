---
name: add-pre-merge
description: Generate the openshift/release CI config to onboard a component repository for cross-component pre-merge e2e testing against an ephemeral environment. Use when a user wants to add pre-merge testing, cross-component e2e, or seaplane compatibility tests to a component repo.
argument-hint: "[component-name]"
---

Follow [Test a component PR in Seaplane](../../../ci/adding-component-pre-merge.md) to generate the component’s CI configuration.

## Inputs to gather

If not provided via `$ARGUMENTS`, ask the user for:

1. **Component** — identify the Seaplane deployment file and keys that set each image to override. Verify them in this repo.
2. **Org and repo** — the GitHub org/repo for the component (e.g., `openshift-online/rosa-seaplane-api`). This determines the CI config path in openshift/release.
3. **Branch** — the branch to configure (default: `main`).
4. **Dockerfile path** — path to the Dockerfile in the component repo (default: `Dockerfile`).
5. **Pipeline image name** — the `to` field for the built image in ci-operator (default: component name with hyphens, e.g., `platform-api`).
6. **Quay.io repo name** — the public repo under `quay.io/rrp-dev-ci/` (default: same as pipeline image name).
7. **Suites** — the suites the job should run.

## Generate the job

Use the guide’s worked example to generate the entries for the repo’s existing `images` and `tests` sections. Match each image override to the keys in its deployment file. For multi-image or Terraform components, use the guide’s linked API or ZOA config as a reference.

Return the YAML, its destination in `openshift/release`, and the remaining steps from the guide to grant push access, validate the config, and trigger the job. Leave application of the config to the user.
