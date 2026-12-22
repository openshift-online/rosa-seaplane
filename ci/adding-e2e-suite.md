# Add a Seaplane e2e suite

Use a new suite when a group of tests should run independently and report its own result in Prow. To extend an existing suite, add tests in the repo that owns it.

## 1. Add the entry point in the component repo

Create `ci/e2e/<suite>/run` and make it executable with `chmod +x`. The directory name is the name CI uses. Pick a name unique across the registered repos.

The runner starts the script in the repo root. For example, the API suite checks its inputs and calls an existing Make target:

```bash
#!/usr/bin/env bash
set -euo pipefail

: "${BASE_URL:?BASE_URL is required}"
export AWS_PROFILE="${CUSTOMER_AWS_PROFILE:?CUSTOMER_AWS_PROFILE is required}"
exec make test-e2e-api
```

Use the inputs and test command your suite needs. Return nonzero on failure and write JUnit results and other artifacts to `$ARTIFACT_DIR`. Suites run in parallel on the same environment, so give test resources unique names and clean them up. See the [API entry point](https://github.com/openshift-online/rosa-seaplane-api/blob/main/ci/e2e/api/run).

## 2. Register the repo if needed

Check [suite-repos.yaml](e2e-hooks/suite-repos.yaml) in `rosa-seaplane`. If the repo is listed, CI can discover the new script in its checkout. For a new component repo, add its `https://github.com/<org>/<repo>.git` URL and the file and key in Seaplane’s deployment config that pin its commit. See [How suite pins work](README.md#how-suite-pins-work).

## 3. Enable the suite

1. Merge the suite’s `run` script into the component’s target branch. To try it before merge, use a separate opt-in job on that PR.
2. In the component’s [ci-operator config](https://github.com/openshift/release/tree/master/ci-operator/config), append the suite to `steps.env.E2E_SUITES` for the [shared PR job](adding-component-pre-merge.md). Keep any inherited suites. Run `make update` and `make checkconfig` in `openshift/release` and include the generated files in the PR.
3. After the config merges, comment `/test on-demand-e2e` on a component PR (use the job’s `as` name if different). Find the suite in the Prow summary and its `suite.log` in the artifacts.

For a nightly, add the suite to that job’s `E2E_SUITES` once its pinned revision contains the `run` script. Update the shared default only when every job that inherits it has the script at its pinned revision.
