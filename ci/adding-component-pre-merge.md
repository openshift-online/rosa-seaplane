# Test a component PR in Seaplane

On a `rosa-seaplane-api` PR, a developer can comment `/test on-demand-e2e` to test the proposed API change in a real Seaplane region. Prow builds the image from the PR, deploys it in a temporary region, runs the selected tests, and reports the results on the PR.

To give your component the same check, tell Prow which image to build, where Seaplane deploys it, and which suites to run. The [shared workflow](https://github.com/openshift/release/tree/master/ci-operator/step-registry/rosa-seaplane/ephemeral-e2e) handles provisioning and teardown. You can use existing suites or [add a suite in your component repo](adding-e2e-suite.md).

## Connect a component to the workflow

1. **Find the image Seaplane deploys.** Locate the file and keys in `rosa-seaplane` that set your component’s image. Choose a public Quay repo under `quay.io/rrp-dev-ci` for PR builds. Give the workflow’s [Quay robot](https://github.com/openshift/release/tree/master/ci-operator/step-registry/rosa-seaplane/image-push) push access.
2. **Add the job.** Edit your repo’s file under `ci-operator/config/<org>/<repo>/` in `openshift/release`. Here’s a single-image example for the platform API. Add the entries to the existing `images` and `tests` sections.

   ```yaml
   images:
     items:
       - dockerfile_path: seaplane-api/Containerfile
         to: platform-api

   tests:
     - as: on-demand-e2e
       always_run: false
       steps:
         workflow: rosa-seaplane-ephemeral-e2e
         dependencies:
           CI_IMAGE_1: platform-api
         env:
           E2E_SUITES: api
           ROSA_REGIONAL_COMPONENTS: |
             - image: CI_IMAGE_1
               repo: quay.io/rrp-dev-ci/platform-api
               target: argocd/config/regional-cluster/seaplane-api/values.yaml
               override:
                 seaplane-api:
                   app:
                     image:
                       repository: IMAGE_REPO
                       tag: IMAGE_TAG
   ```

   Adapt three parts for your component:
   - **Build.** Set `dockerfile_path` to your Containerfile. Use the same image name in `to` and `dependencies.CI_IMAGE_1`.
   - **Deploy.** Set `repo` to the Quay destination and `target` to the file from step 1. Match the `override` keys to that file. Prow fills in `IMAGE_REPO` and `IMAGE_TAG` on the temporary CI branch.
   - **Test.** Set `E2E_SUITES` to the suites your change can affect, separated by spaces. Use a suite directory name from a [registered repo](e2e-hooks/suite-repos.yaml). See [API suites](https://github.com/openshift-online/rosa-seaplane-api/tree/main/ci/e2e) for examples.

3. **Enable and run it.** Run `make update` and `make checkconfig` in `openshift/release`. Include the generated files in the config PR. After it merges, comment `/test on-demand-e2e` on a PR in your component repo.

## Vendored helm chart

When `target` sits in a wrapper chart whose `Chart.sources.yaml` repository is the component repo under test, provision rebuilds that chart before the temporary branch is pushed. The tree is the PR merged into its base when `PULL_BASE_SHA` is a full commit SHA, `PULL_BASE_REF` is set, and `PULL_NUMBER` is numeric. That is the same source the image build uses. If any of those are missing, the recorded commit is packaged by itself. One checkout is packaged into every matching chart:

1. Sets the source `revision` to that merge commit.
2. If the chart `version` changed, updates the wrapper dependency to match. The version has to be a Helm chart version.
3. Rebuilds `charts/<name>-<version>.tgz` and rewrites `Chart.sources.sha256`.

No extra job keys are required. The API on-demand job overrides both the platform-api and seaplane-operator images, so both vendored charts are rebuilt from that merge and deployed with the PR images. The image override stays in the wrapper values; the rebuilt archive is what carries chart edits from the PR and from base.

`PR_SOURCE_SHA` still fills a non-vendored child-chart ref. Vendored charts are updated from `Chart.sources.yaml` and the rebuilt archive.

A local provision can pass `COMPONENT_PR_REPOSITORY` (`owner/name` or a GitHub URL) and `COMPONENT_PR_SHA` (a full commit SHA). That commit is packaged as-is unless `PULL_BASE_SHA`, `PULL_BASE_REF`, and a numeric `PULL_NUMBER` are all set. Without a full SHA, pinned charts stay as they are.

## Working examples

| Component CI config                                                                                                                                        | PR comment                | Example                                                  |
| ---------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------- | -------------------------------------------------------- |
| [API](https://github.com/openshift/release/blob/master/ci-operator/config/openshift-online/rosa-seaplane-api/openshift-online-rosa-seaplane-api-main.yaml) | `/test on-demand-e2e`     | Override multiple Helm images.                           |
| [ZOA](https://github.com/openshift/release/blob/master/ci-operator/config/openshift-online/rosa-seaplane-zoa/openshift-online-rosa-seaplane-zoa-main.yaml) | `/test on-demand-e2e`     | Override images in Terraform inputs.                     |
| [HyperShift](https://github.com/openshift/release/tree/master/ci-operator/config/openshift/hypershift)                                                     | `/test e2e-rosa-seaplane` | Test operator images with a branch-specific OCP payload. |
