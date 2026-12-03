# E2E CI (v2): One Environment, Repo-Owned Parallel Suites

This page documents the restructured e2e CI flow ([ROSAENG-75283]): every job
provisions or targets **one** environment, runs the **selected** e2e suites **in
parallel**, and runs the tests that match the component versions actually
deployed. Each suite lives in the repo that owns the feature.

It is the authoritative reference for the flow's contracts. The implementation
is spread across three places:

| Piece                                                                                | Where                                                                             |
| ------------------------------------------------------------------------------------ | --------------------------------------------------------------------------------- |
| Suite entry points `ci/e2e/<suite>/run`                                              | rosa-seaplane-api (api, monitoring, rosa-cli, lifecycle), rosa-seaplane-zoa (zoa) |
| Pin registry + `check-e2e-pins` presubmit + platform hooks                           | this repo (`ci/e2e-hooks/`, `ci/check-e2e-pins.sh`)                               |
| `rosa-seaplane-e2e-env` / `rosa-seaplane-e2e-run` steps, ephemeral v2 workflow, jobs | [openshift/release] step registry + `ci-operator/config/`                         |

The legacy flow (the sequential `ci/e2e-tests.sh` script) still runs the
blocking jobs until the v2 jobs have soaked green; it is retired by
[ROSAENG-75291].

## Architecture

Three pillars, contrasted with the legacy flow:

1. **Run test suites side by side** — one environment per run, all selected
   suites at the same time (including several concurrent cluster creations).
   Shorter wall-clock at the same AWS cost.
2. **Each team owns its tests** — each repo exposes its tests behind
   `ci/e2e/<suite>/run`; the runner is generic and knows nothing about any
   particular suite (it discovers entry points by directory convention and
   takes repo/commit information from `e2e.env`, never from a hardcoded list).
3. **Tests match what's deployed** — each suite repo is checked out at the
   exact commit rosa-seaplane pins, or — for the repo whose CI runs the job —
   the job's own source (PR merged into its base). A new test starts running
   the night its feature is deployed, instead of failing nightlies until the
   platform is bumped.

A v2 job is a multi-stage Prow workflow with two test-phase steps:

```
pre:   [resolve-ocp-image -> image-push -> provision]      (ephemeral jobs only)
test:  rosa-seaplane-e2e-env  ->  rosa-seaplane-e2e-run
post:  teardown                                               (ephemeral jobs only)
```

- **`rosa-seaplane-e2e-env`** resolves the environment (endpoints, region,
  credentials mounts) and the suite pins into a plain `e2e.env` file in
  `SHARED_DIR`. Includes a readiness check: when customer credentials are
  mounted, they must work — the step fails with "environment not ready" so no
  suite starts on a broken environment.
- **`rosa-seaplane-e2e-run`** sources the platform hooks, checks out every
  suite repo at its pin (or the PR's merged source for the repo under test),
  validates `E2E_SUITES`, runs the selected suites in parallel with per-suite
  artifact directories, logs and timeouts, prints a PASS/FAIL summary per
  suite, and runs the final env dump on failure.

Standing-environment jobs (integration, stage) use the same two steps with
int/stage credential variant refs (`rosa-seaplane-e2e-env-int/-stage`,
`rosa-seaplane-e2e-run-int/-stage`) and no provisioning/teardown — the
environment is shared and pre-existing.

## Pin registry and pin rules

The pin registry, [`ci/e2e-hooks/suite-repos.yaml`], is the single source of
truth for "which commit of each suite repo is deployed". Each suite lists its
pins with a `source` (file + key) in this repo; the `check-e2e-pins` presubmit
and the `rosa-seaplane-e2e-env` step both read it.

The rules:

- **P1 — resolved like the deployment.** Config keys are read from the rendered
  `deploy/<env>/<region>/_merged_config.yaml`; ArgoCD values are the base
  `values.yaml` overlaid by `deploy/<env>/<region>/argocd-values-*.yaml` (env
  layer wins).
- **P2 — newest-pin-wins.** A pin may only be bumped to a commit that is a
  descendant of the previous value (single line of history). Multiple pins of
  the same suite may bump together. Pins with an explicit `bump_together:
<group>` **must** move together: if one member bumps, all members bump in
  the same change (e.g. zoa's lambda/runner/boundary images, built from one
  commit).
- **P3 — full 40-char SHAs** (optionally `@sha256:<digest>`). Short tags and
  branch names fail the check — unless an entry sets `enforce: false`, which
  downgrades the failure to a warning. Use temporarily for legacy pins and
  remove as soon as they are re-pinned (the zoa Konflux tags currently carry
  this waiver).
- **P4 — pins are read from the provisioned commit, before CI overrides.**
  `rosa-seaplane-e2e-env` reads the registry at the rosa-seaplane commit that
  was actually provisioned (ephemeral) or resolved for the environment
  (standing) — not at the PR under test — so tests match what is deployed, not
  what the PR changes.

`rosa-cli` is intentionally **not** registered: it is a test tool, not a
deployed component, and its checkout branch (`seaplane-v2`) is not a SHA, so
ancestry and format checks are meaningless for it. Instead its repo/branch is
exported to the environment (see
[How source reaches a suite](#how-source-reaches-a-suite)).

Rollback escape hatch: add the `skip-pin-ancestry` label to a PR to bypass the
P2 ancestry check (incidents only — the label makes the override visible in
the PR timeline).

## e2e.env contract

`e2e.env` is a plain `KEY=value` file written to `SHARED_DIR` by
`rosa-seaplane-e2e-env`. The runner sources it with auto-export so every key
reaches the suite processes.

| Key                                                         | Meaning                                                                                                                                  |
| ----------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------- |
| `E2E_SRC_<suite>`                                           | `<repo-url>@<sha>` for every registered suite (`rosa-cli` -> `E2E_SRC_ROSA_CLI`; hyphenated suite names use underscores in the variable) |
| `BASE_URL`                                                  | Platform API URL                                                                                                                         |
| `RHOBS_API_URL`                                             | RHOBS API URL (monitoring suite)                                                                                                         |
| `ZOA_RC_API_URL` / `ZOA_MC_API_URL` / `ZOA_DEPLOYMENT_NAME` | ZOA endpoints / regional deployment name                                                                                                 |
| `CLUSTER_PREFIX`                                            | Prefix for test cluster names: `eph-<hash>-` for ephemeral runs, empty for standing environments                                         |
| `OCP_IMAGE`                                                 | OCP release pullspec for suites that create HCP clusters                                                                                 |
| `AWS_DEFAULT_REGION`                                        | Environment region                                                                                                                       |

**No secrets.** AWS credentials stay in the Prow-mounted secret
(`AWS_CONFIG_FILE` points at the mounted `aws_config`); `e2e.env` never
carries credentials.

## Suite entry-point contract

A suite is an executable `ci/e2e/<suite>/run` script in a suite repo. The
runner discovers every such entry point across the checked-out repos — a suite
name defined by two repos is an error. Contract:

- **Executable** (`100755`) — discovery silently skips files without the bit.
- **Isolated** — no shared state, no ordering between suites; clean up anything
  you create.
- **Inputs from the environment**: `e2e.env` keys plus `E2E_SUITE_ENV`
  overrides. Fail fast on missing required inputs.
- **Artifacts** — JUnit and logs go to `$ARTIFACT_DIR` (the runner points it
  at a per-suite directory).
- **Timeouts** — the runner wraps each suite in `timeout(1)` bounded by
  `E2E_SUITE_TIMEOUT` (default `1h`); a timeout counts as a normal failure and
  the environment dump still runs.
- **Optional endpoints** — specs needing an optional endpoint (e.g.
  `E2E_ALERTMANAGER_URL`) skip when it is unset rather than failing.

See [rosa-seaplane-api's `ci/e2e/README.md`] for the concrete suite table, and
[Adding a brand-new suite](#adding-a-brand-new-suite) for why a new suite only
starts running once the deployed pin advances past its entry point.

## How source reaches a suite

The runner — not the suite — decides which commit of which repo each suite
runs against. A suite never clones anything itself (the one exception being
rosa-cli consumers, below); it works from its working directory and the
environment. Three rules, checked in order:

1. **The repo under test gets the PR's source, merged into its base.** The
   runner identifies the repo whose CI runs the job from `JOB_SPEC`
   (`.refs.org`/`.refs.repo`, with a Prow `REPO_OWNER`/`REPO_NAME` fallback).
   In a PR job, that repo is checked out as the merge of
   `refs/pull/<N>/head` (`PULL_PULL_SHA`) onto `PULL_BASE_SHA` on
   `PULL_BASE_REF` — the exact source ci-operator builds the images under
   test from. The pull ref lives on the upstream repo, so fork PRs work. In
   periodic jobs (no `PULL_NUMBER`), the repo under test is checked out at
   its pin like every other suite.
2. **`rosa-cli` is exported, not checked out.** Because it is not a registered
   deployed component (see above), its registry entry is exported to the
   environment as `ROSA_REPO_URL` / `ROSA_REPO_BRANCH` (the pin value is the
   `seaplane-v2` branch, not a SHA). Suites that need the rosa CLI clone and
   build it themselves from those variables and export `ROSA_CLI_BIN` for
   their specs (see the `lifecycle` suite for the pattern).
3. **Every other suite repo is checked out at its pin.** `e2e.env` carries
   `E2E_SRC_<suite>=<url>@<sha>` per registered suite; the runner checks each
   out at that exact SHA. The suite's `run` script executes with its repo as
   the working directory, so resolving the repository root via `git rev-parse
--show-toplevel` finds that checkout without the suite knowing where the
   SHA came from.

Besides `e2e.env`, suites see the raw Prow job context when it exists:
`PULL_NUMBER`, `PULL_PULL_SHA`, `PULL_BASE_SHA`, `PULL_BASE_REF`,
`REPO_OWNER`/`REPO_NAME` and `JOB_SPEC` — useful for tagging results or
linking back to the PR. `E2E_SUITE_ENV` (job-level) is the sanctioned way to
pass extra `KEY=VALUE` inputs to suites without touching the contracts.

If your suite needs source from a repo that is neither the repo under test nor
a registered suite, follow the `rosa-cli` pattern: register the repo in the
pin registry and consume the exported `E2E_SRC_*`-derived variables instead of
hardcoding clone URLs.

## Adding a brand-new suite

The full checklist, in order. Steps 1 and 2 can be one PR per repo; steps 3–5
are where the suite actually starts running.

1. **Write the suite in the repo that owns the tests** — `ci/e2e/<suite>/run`
   per the [entry-point contract](#suite-entry-point-contract) (executable,
   isolated, fail-fast inputs, JUnit/logs to `$ARTIFACT_DIR`). Wrap an
   existing `make test-e2e-<suite>` target or add one; document the suite in
   that repo's `ci/e2e/README.md` table.
2. **Register pins (only if the owning repo is a deployed component)** — add
   the suite's pins to [`ci/e2e-hooks/suite-repos.yaml`] in this repo. If the
   repo is already registered (`api`, `zoa`), nothing to do: the new entry
   point is discovered automatically in that repo's checkout.
3. **Select the suite in openshift/release** — add it to the jobs that should
   run it via `E2E_SUITES`, or to the default in the `rosa-seaplane-e2e-run`
   refs (see [Adding a suite to a job](#adding-a-suite-to-a-job)), then run
   `make update` and commit the regenerated job files with the config
   change.
4. **Validate** — trigger `/test on-demand-e2e-v2` from a PR in the owning
   repo: the repo-under-test checkout carries your unmerged `run` script, so
   the suite is exercisable before anything deploys. (Note `E2E_SUITES` is
   job config, not a per-trigger flag — step 3 must land, or be rehearsed
   with pj-rehearse, before the on-demand job will select the new suite.)
5. **Let the pin advance** — in nightlies the suite only becomes discoverable
   once the deployed pin passes the commit adding the `run` script (P4). This
   is the mechanism that keeps nightlies green during rollout: a suite and
   its feature ship together. Until then the runner reports
   `unknown suite '<name>'` if selected but not yet deployed — bump the pin
   or wait for the regular rollout.

That last rule also means ordering matters for a **new suite that tests a new
feature**: merge the suite (step 1) before or with the feature's pin bump, so
the pin that deploys the feature also carries the tests for it.

## Platform hooks

[`ci/e2e-hooks/before-suites.sh`] is sourced by the runner before any suite
starts; [`ci/e2e-hooks/after-suites.sh`] once after all suites finish. They own
the platform-level setup/teardown so individual suites don't race each other:

- **AWS profiles** (`rrp-rc`, `rrp-mc`, optional `rrp-customer`) from the
  mounted credentials; `RC_AWS_PROFILE` / `AWS_DEFAULT_REGION` exported, but
  never a global `AWS_PROFILE` — each suite picks its own identity.
- **RC account registration + customer-account allowlisting**, once, before
  any suite (concurrent suites never race the registration). Suites that need
  the customer account check `E2E_CUSTOMER_ALLOWLISTED` and fail fast on
  `false`.
- **Alertmanager tunnel** for silence e2e specs (ephemeral environments only;
  opt out with `E2E_SKIP_ALERTMANAGER_FORWARD=true`), stopped by
  `after-suites.sh` or the runner's exit trap.
- **Final env dump on failure** (`dump-env.sh`, S3-only — logs may contain
  sensitive data): once, on top of any per-suite pre-cleanup dumps; dump keys
  are unique per invocation so parallel dumps never overwrite each other.

## Operational knobs

| Knob                             | Default                       | Effect                                                                                                                                                                                                       |
| -------------------------------- | ----------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `E2E_SUITES`                     | `api zoa rosa-cli monitoring` | Space-separated suite list; unknown suite fails before anything starts. Default lives in the `rosa-seaplane-e2e-run` ref env in [openshift/release]; see [Adding a suite to a job](#adding-a-suite-to-a-job) |
| `E2E_SUITE_ENV`                  | —                             | `KEY=VALUE` per line, applied after `e2e.env` (wins); e.g. `ROSA_LABEL_FILTER=seaplane-sanity`                                                                                                               |
| `E2E_SUITE_TIMEOUT`              | `1h`                          | Per-suite `timeout(1)` bound                                                                                                                                                                                 |
| `ROSA_REGIONAL_PLATFORM_REF`     | —                             | Full 40-char SHA; pins resolution (and hook checkout) to an exact rosa-seaplane commit                                                                                                                       |
| `ROSA_SEAPLANE_GIT_REF`          | `main`                        | Branch whose HEAD is resolved for pin resolution on standing environments                                                                                                                                    |
| `E2E_ENVIRONMENT` / `E2E_REGION` | —                             | Restrict pin resolution to one rendered environment/region directory                                                                                                                                         |
| `OCP_IMAGE`                      | —                             | OCP release pullspec override                                                                                                                                                                                |
| `E2E_SKIP_ALERTMANAGER_FORWARD`  | —                             | `true` disables the Alertmanager tunnel                                                                                                                                                                      |
| PR label `skip-pin-ancestry`     | —                             | Bypass the P2 ancestry check (rollback escape hatch)                                                                                                                                                         |

The `check-e2e-pins` presubmit enforcing the pin rules runs on every PR to
this repo.

### Adding a suite to a job

Selecting which suites run is a **per-job** decision made in the ci-operator
config in [openshift/release]; nothing in this repo needs to change. Two
mechanisms, with the live examples:

- **Inherit the default** — the default suite list is declared once in the
  `rosa-seaplane-e2e-run` step ref env (and its int/stage variants) in
  [openshift/release]. rosa-seaplane's jobs rely on it:

  ```yaml
  # ci-operator/config/openshift-online/rosa-seaplane/...-main.yaml
  - as: nightly-integration-v2
    cron: 0 8 * * *
    steps:
      pre:
        - ref: rosa-seaplane-e2e-env-int
      test:
        - ref: rosa-seaplane-e2e-run-int # runs the default suite set
  ```

- **Opt in explicitly** — set `E2E_SUITES` on the job to run something other
  than the default. rosa-seaplane-api's on-demand job does this (same value
  as the default today, so the selection is visible and greppable):

  ```yaml
  # ci-operator/config/openshift-online/rosa-seaplane-api/...-main.yaml
  - always_run: false
    as: on-demand-e2e-v2
    steps:
      env:
        E2E_SUITES: api zoa rosa-cli monitoring
      workflow: rosa-seaplane-ephemeral-e2e-v2
  ```

A suite that exists in the checked-out source but is not selected (e.g.
`lifecycle`, present in rosa-seaplane-api but not in the default list yet) is
reported with a loud `NOTE: discovered suite ... is not selected` in the job
log — it does not fail the job. To run it everywhere, change the default in
the step refs; to run it in specific jobs only, add it to those jobs'
`E2E_SUITES`.

The full checklist for a **new** suite (entry point + pins + selection) is in
[Adding a brand-new suite](#adding-a-brand-new-suite).

[rosaeng-75283]: https://redhat.atlassian.net/browse/ROSAENG-75283
[rosaeng-75291]: https://redhat.atlassian.net/browse/ROSAENG-75291
[openshift/release]: https://github.com/openshift/release
[`ci/e2e-hooks/suite-repos.yaml`]: ../ci/e2e-hooks/suite-repos.yaml
[`ci/e2e-hooks/before-suites.sh`]: ../ci/e2e-hooks/before-suites.sh
[`ci/e2e-hooks/after-suites.sh`]: ../ci/e2e-hooks/after-suites.sh
[rosa-seaplane-api's `ci/e2e/README.md`]: https://github.com/openshift-online/rosa-seaplane-api/blob/main/ci/e2e/README.md
