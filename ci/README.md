# CI

The [Seaplane CI configs in openshift/release](https://github.com/openshift/release/tree/master/ci-operator/config/openshift-online/rosa-seaplane) define the PR checks and periodic jobs.

## Run e2e on a PR

Post this comment on the rosa-seaplane PR:

```text
/test on-demand-e2e
```

Prow provisions an ephemeral environment from the PR, runs the suites, and starts teardown. Open the check on the PR and look for the e2e test summary. Each selected suite has its own `suite.log` in the job artifacts. If CI collects environment logs on failure, the build log gives their S3 location.

## E2e for component repos

To test an image built from a component PR, [set up a pre-merge job in the component repo](adding-component-pre-merge.md). Prow deploys that image in a fresh Seaplane region and runs the existing suites you select. When the image override targets a wrapper chart vendored from that repo, provision rebuilds the chart `.tgz` and checksum from the PR merged into its base, the same tree the image was built from.

If a group of tests needs its own result in Prow, [add an e2e suite in the repo that owns the tests](adding-e2e-suite.md).

## Nightly coverage

These jobs run daily. For individual test coverage, see the suite guides in [rosa-seaplane-api](https://github.com/openshift-online/rosa-seaplane-api/blob/main/ci/e2e/README.md#suites) and [rosa-seaplane-zoa](https://github.com/openshift-online/rosa-seaplane-zoa/blob/main/docs/e2e-testing.md).

| Job history in Prow                                                                                                                                                                                      | Environment under test                                                                      | Tests                                                           |
| -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------- | --------------------------------------------------------------- |
| [`nightly-ephemeral`](https://prow.ci.openshift.org/job-history/gs/test-platform-results/logs/periodic-ci-openshift-online-rosa-seaplane-main-nightly-ephemeral)                                         | New single-region environment provisioned for the run                                       | Seaplane e2e suites                                             |
| [`nightly-integration`](https://prow.ci.openshift.org/job-history/gs/test-platform-results/logs/periodic-ci-openshift-online-rosa-seaplane-main-nightly-integration)                                     | Standing integration environment tracking `main`                                            | Seaplane e2e suites                                             |
| [`nightly-stage`](https://prow.ci.openshift.org/job-history/gs/test-platform-results/logs/periodic-ci-openshift-online-rosa-seaplane-main-nightly-stage)                                                 | Standing stage environment at the [promoted revision](../docs/sop/environment-promotion.md) | Seaplane e2e suites                                             |
| [`periodics-e2e-aws-eks-ovn-conformance`](https://prow.ci.openshift.org/job-history/gs/test-platform-results/logs/periodic-ci-openshift-online-rosa-seaplane-main-periodics-e2e-aws-eks-ovn-conformance) | Hosted cluster on an EKS management cluster                                                 | [OpenShift conformance suite](hypershift-conformance/README.md) |

## How Seaplane e2e suites run

| Run                    | Seaplane configuration                                          | Test source                                                                                                                     |
| ---------------------- | --------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------- |
| Seaplane PR            | The proposed platform configuration, deployed in a fresh region | Suite repos at the revisions in the PR’s deployment config                                                                      |
| Component PR           | A fresh region with the PR-built image                          | For a registered suite repo under test, the PR merged into its base. Other suite repos use the platform’s configured revisions. |
| Seaplane suite nightly | The environment listed in [Nightly coverage](#nightly-coverage) | The [newest deployed pin](#how-suite-pins-work) for each registered suite repo                                                  |

## How Prow uses the ephemeral provider

Prow calls the [ephemeral provider](ephemeral-provider/README.md) to create a region, runs the suites, then calls the provider again for teardown. Both calls use the same Prow build ID to find the environment. See the [workflow steps](https://github.com/openshift/release/tree/master/ci-operator/step-registry/rosa-seaplane/ephemeral-e2e).

```mermaid
sequenceDiagram
    participant CI as Prow
    participant EP as Ephemeral provider
    participant AWS as AWS CodePipeline
    CI->>EP: Provision from the job’s Seaplane source
    EP->>EP: Push rendered config to a temporary CI branch
    EP->>AWS: Create regional and management cluster pipelines
    AWS-->>EP: Clusters provisioned from the CI branch
    EP-->>CI: Save Terraform outputs for the test steps
    CI->>CI: Resolve endpoints and test commits, then run suites in parallel
    CI->>EP: Tear down this environment
    EP->>AWS: Start cluster destruction
```

- **Ephemeral teardown** can run asynchronously. A job configured for full teardown waits for cluster destruction, then removes the pipelines, bootstrap resources, and CI branch.
- **Integration and stage** skip the provider. Prow reads the standing environment’s endpoints and AWS profiles from its [CI secret group](https://docs.ci.openshift.org/how-tos/adding-a-new-secret-to-ci-gsm/), then runs the suites.

## How suite pins work

[suite-repos.yaml](e2e-hooks/suite-repos.yaml) lists the image tags and chart revisions to read from the target environment’s deployment config. For each registered repo, the nightly runs tests from the newest pinned commit. Later tests wait until a pin advances. The ROSA CLI suite builds and tests the CLI at the ROSA repo’s configured ref.

```mermaid
flowchart TD
    subgraph deployed["Target environment’s deployment config"]
        api["Platform API image: commit A"]
        chart["Operator chart: commit A"]
        operator["seaplane-operator image: commit B"]
    end
    api --> checkout
    chart --> checkout
    operator --> checkout
    checkout["Check out rosa-seaplane-api at B"] --> tests["Run the selected suites from B"]
```

Here the operator pin selects B. A test that needs an API change from B can fail while the API is still at A.

Jobs set `E2E_SUITES` or inherit the default from their [runner step](https://github.com/openshift/release/blob/master/ci-operator/step-registry/rosa-seaplane/e2e-run/rosa-seaplane-e2e-run-ref.yaml). Each selected suite runs its `ci/e2e/<suite>/run` script.

## Triggering the E2E job manually

Sign in to the [core CI console](https://console.core.ci.openshift.org/), choose **Copy login command** from the user menu, and run it in your shell. Set `job` to a Seaplane job name from the [nightly table](#nightly-coverage) and run the command.

```bash
job=nightly-integration
curl -fsS -X POST https://gangway-ci.apps.master.ci.devcluster.openshift.com/v1/executions \
  -H "Authorization: Bearer $(oc whoami -t)" \
  -H 'Content-Type: application/json' \
  -d "{\"job_name\":\"periodic-ci-openshift-online-rosa-seaplane-main-${job}\",\"job_execution_type\":\"1\"}"
```

Open the job’s [Prow history](#nightly-coverage) to follow the run. For API access or execution status, see the [Gangway guide](https://docs.ci.openshift.org/how-tos/triggering-prowjobs-via-rest/).

## Running locally

Run `make ephemeral-e2e`, `make int-e2e`, or `make stage-e2e` against an existing environment. At the start of each run, the [local launcher](../scripts/dev/run-ci-e2e.sh) resolves the latest commit on `openshift/release` main and uses it for both Prow steps and their defaults. See [Run E2E Tests](../docs/development-environment.md#run-e2e-tests) for suite selection, source overrides, and artifacts.
