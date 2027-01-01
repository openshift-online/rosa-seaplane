# Provisioning a Development Environment

Ephemeral environments are short-lived, isolated stacks for developing and testing the ROSA Seaplane. All commands run inside a container on your local machine (podman or docker) and interact with shared development AWS credentials (central, regional, management accounts).

Each environment gets a unique ID that prefixes all provisioned resources, keeping environments isolated from each other. The ephemeral provider creates a managed clone of your remote branch and uses it to drive provisioning and ArgoCD syncs. To push subsequent changes into a running environment, use [Resync](#resync).

## Prerequisites

The following tools must be in `PATH` for all ephemeral environment commands:

| Tool              | Purpose                                     |
| ----------------- | ------------------------------------------- |
| `git`             | Repository operations                       |
| `python3`         | Config rendering                            |
| `uv`              | Python script runner (SAML credentials)     |
| `fzf`             | Interactive selection menus                 |
| `podman`/`docker` | Running the ephemeral environment container |

Port forwarding additionally requires `aws` and `lsof`.

The ephemeral environment scripts prefer Podman when both container engines are
installed. A non-empty `CONTAINER_ENGINE` environment variable overrides that
selection (for example, `CONTAINER_ENGINE=podman make ephemeral-provision`).
Provisioning, resync, teardown, and branch swaps print a warning if this override is set.
They also warn when `SEAPLANE_CI_GITHUB_TOKEN` or `GITHUB_TOKEN` supplies the
GitHub token instead of SSM Parameter Store. The former takes precedence when
both are set; token values are never printed.

### AWS Account Setup

By default, scripts look for account ID files in the `rosa-seaplane-internal` sibling repo:

- **Ephemeral (dev)**: `../rosa-seaplane-internal/infra/accounts/eph-dev/terragrunt-accounts.json`
- **Integration**: `../rosa-seaplane-internal/infra/accounts/int/terragrunt-accounts.json`

If you have the internal repo checked out alongside this one, no extra setup is needed.

To override, set `RRP_ACCOUNTS_DEV` (ephemeral) or `RRP_ACCOUNTS_INT` (integration) to point to a
different file. Both use the Terragrunt account snapshot shape — account IDs live under the region,
the control account replaces `central`, and the HCP account is used as the e2e customer account:

```json
{
  "control_account_id": "<control-account-id>",
  "us-east-1": {
    "rc_account_id": "<rc-account-id>",
    "mc_account_ids": { "mc01": "<mc-account-id>" },
    "hcp_account_id": "<hcp-account-id>"
  }
}
```

Alternatively, set `RRP_AWS_PROFILES_PRESET=1` to skip the built-in credential setup entirely and manage your own AWS profiles (profiles must be named `rrp-ephemeral-{central,rc,mc,customer}` for ephemeral or `rrp-int-{rc,mc,customer}` for integration).

## Provision

> ⚠️ _Ensure your changes are pushed to the remote branch before provisioning — the environment is built from the remote ref, not your local working tree._

```bash
# Interactive — fzf picker for remote and branch
make ephemeral-provision

# Explicit — skip the picker
make ephemeral-provision REPO=owner/repo BRANCH=my-feature
```

On success the command prints the environment ID as well as guidance to interact with the environment.

The region is derived from the environment config (see [Customizing Your Environment](#customizing-your-environment)). By default it provisions in `us-east-1`.

To view and interact with provisioned environments at a later point in time, see [List Environments](#list-environments).

## Resume Failed Provisioning

If provisioning fails after the ephemeral branch has been created, resync and resume the same environment without creating another branch or environment state record:

```bash
make ephemeral-provision-resume ID=6bd2d3d7
```

By default, resume first resets the ephemeral branch to the latest source branch, reapplies `.ephemeral-env/` overrides, renders, and force-pushes the result. It then reuses existing Terraform state, CodePipelines, and CodeBuild resources and retries the infrastructure executions. Use `RESYNC=false` to resume from the existing remote branch without changing it:

```bash
make ephemeral-provision-resume ID=6bd2d3d7 RESYNC=false
```

Ephemeral CodePipeline push triggers remain enabled. A push matching a pipeline's
branch and file-path filters starts that pipeline, and the provider adopts the
execution for the pushed SHA. On initial creation, the provider adopts the
pipeline's automatically started execution. A resume without a matching push
reuses an active execution at that SHA or starts a retry if the pipeline is idle.
See [CodePipeline Cluster Lifecycle](design/codepipeline-cluster-lifecycle.md)
for the trigger and execution details.

Automatic resync stops before the force-push if the environment has active CodePipeline executions, preventing concurrent infrastructure changes. Wait for those executions to finish and retry, or use `RESYNC=false` if the existing branch should be retained.

## Customizing Your Environment

By default, ephemeral environments use the preset in `config/ephemeral/` (bastion enabled, single MC in `us-east-1`). You can replace this config entirely for your local development by creating a `.ephemeral-env/` directory in the repo root.

### Structure

The `.ephemeral-env/` directory must mirror the `config/<env>/` structure:

```
.ephemeral-env/
├── defaults.yaml        # Environment-level defaults (optional)
└── us-east-1.yaml       # Region config (exactly one region file required)
```

This directory is gitignored — it only affects your local machine.

### Constraints

- Exactly **one region file** (besides `defaults.yaml`) must exist — the ephemeral provisioner deploys to a single region.
- The region file must define **`provision_mcs`**. The default ephemeral topology contains one management cluster (`mc01`), while additional entries can be rendered when the corresponding account and runtime support are available.
- AWS account IDs are injected automatically from credentials — do not set `aws.account_id` or `aws.management_cluster_account_id`.

### Examples

Use default topology but enable bastion and change instance families:

```yaml
# .ephemeral-env/defaults.yaml
regional_cluster:
  enable_bastion: true
  node_instance_families: ["m7i"]

management_cluster_defaults:
  enable_bastion: true
  node_instance_families: ["m7i"]
```

```yaml
# .ephemeral-env/us-east-1.yaml
provision_mcs:
  mc01: {}
```

Provision in a different region:

```yaml
# .ephemeral-env/us-east-2.yaml
provision_mcs:
  mc01: {}
```

Enable write access to SRE tools (Grafana, ArgoCD):

```yaml
# .ephemeral-env/defaults.yaml
regional_cluster:
  enable_write_sre_tools: true
```

```yaml
# .ephemeral-env/us-east-1.yaml
provision_mcs:
  mc01: {}
```

By default (`enable_write_sre_tools: false`) Grafana is provisioned with anonymous
Viewer access and ArgoCD disables the admin account with anonymous read-only access.
Setting this flag to `true` restores admin access to both. This flag can only be set
to `true` for ephemeral environments — `render.py` enforces this at render time.

### Applying Changes

Overrides are applied during `provision` and `resync`. To update a running environment after editing `.ephemeral-env/`:

```bash
make ephemeral-resync ID=<id>
```

### Installer-role PoC infrastructure

Installer-role infrastructure and API configuration are always provisioned on this
PoC branch. No enablement override is needed.

When `account_access_table_arn` is empty, the regional pipeline provisions the
environment's on-demand DynamoDB association table before the regional cluster.
Table state lives at `account-access-dynamodb/<environment-id>.tfstate` in the
owning deployment's regional Terraform state bucket, separately from RC state.
The table hosting region defaults to the deployment region and can be overridden
with `account_access_table_region`.

The unique `account_access_environment_id` defaults to `ephemeral-<eph_prefix>`
for ephemeral environments and the environment name for standing environments.
Additional regional consumers supply the owner's `account_access_table_arn`,
`account_access_table_region`, and `account_access_environment_id`. An explicit
ARN uses the existing table without provisioning another one. Keep the owner's
configured ARN empty so subsequent runs continue managing its table state.

Platform API receives a dedicated Pod Identity role for its configured service
account (`platform-api/platform-api-sa` by default). That one role can access
the configured authz tables, read/write association records, and assume only
this deployment's installer jump role. The
operator has a separate Pod Identity role with read-only association-table
access and permission to assume the same jump role. The jump role trusts both
regional workload roles and can assume customer roles tagged
`seaplane-access=true`. Terraform disables EKS session tags for the platform API
association so they do not propagate through the jump and customer roles. The API
workload trust is restricted to its AWS account and EKS cluster; the association
selects the namespace and service account.
Terraform exports the workload/jump ARNs and table ARN/region, and bootstrap
writes `account_access_environment_id`, `installer_jump_role_arn`,
`account_access_table_arn`, and `account_access_table_region` on ArgoCD's cluster
identity secret. The regional ApplicationSet passes these values to
`seaplane-api.installerRole` in the API chart and `seaplane.helmValues.installerRole`
in the operator chart.

The API chart creates the ConfigMap, read-only mount,
`INSTALLER_ROLE_CONFIG_FILE` variable, and pod checksum that restarts pods on
configuration changes. It defaults to format version `1`, trust-template version
`"1"`, and `arn:aws:iam::aws:policy/service-role/ROSAInstallerPolicy`. Environment
IDs must be 1–128 letters, digits, underscores, or hyphens and start with a letter
or digit. Jump-role and table ARNs must use the commercial `aws` partition.

The API chart revision and built image must both contain the PoC's required
installer-role configuration support. The chart revision is pinned in
`argocd/config/regional-cluster/seaplane-api/Chart.sources.yaml` and the image in
`argocd/config/regional-cluster/seaplane-api/values.yaml`.

Each deployment keeps its own workload and jump roles. Cross-account consumers
also need both exact workload role ARNs (platform API and operator) added to the table owner's
`account_access_consumer_role_arns`; same-account consumers need no table resource
policy. Existing NAT routes and HTTPS egress support cross-region table access;
the local DynamoDB gateway endpoint handles local traffic. No replicas are created.

The operator creates an internal `PreflightResource` for each Cluster and checks
that its account association is current and that the two-hop installer-role
assumption succeeds. Results are asynchronous and stored on the PreflightResource,
then summarized in `Cluster.status.preflight`. Both checks block HyperShift
resource rendering by default; the per-check policy is stored in the internal
resource spec.

Regional teardown preserves this shared table, including when the owning RC is
removed. After **all** consumers and tests finish, remove their test associations
and explicitly destroy the table using its separate Terraform root. With
credentials for the owning account, initialize that root against the state
bucket/key above and run:

```bash
terraform -chdir=terraform/config/account-access-dynamodb-provisioning destroy \
  -var-file=/path/to/account-access.tfvars
```

The variable file must retain the owner's environment ID, hosting region, and
resource tags (`account_access_environment_id`, `region`, `environment`,
`eph_prefix`, `app_code`, `service_phase`, `cost_center`). Ephemeral defaults disable
PITR and deletion protection for disposable tests. If protection was enabled,
first apply `account_access_deletion_protection=false` to this state. Preserve the
owner's state bucket and state until final cleanup completes. Regional teardown
does not delete customer installer roles created by ROSA; their cleanup belongs
to the acceptance harness after every environment finishes using them.

## List Environments

Lists environments you have provisioned from your local machine. State is cached in the `.ephemeral-envs` file in the repo root — you can clear it at any time by deleting the file.

To interact with a previously provisioned environment, list your environments and pass the ID to the relevant command (e.g. `make ephemeral-shell ID=<id>`).

```bash
make ephemeral-list
```

Example:

```
Ephemeral environments:

ID           REPO                                          BRANCH                    REGION       STATE                  CREATED              API_URL                                                      RHOBS_API_URL
------------ --------------------------------------------- ------------------------- ------------ ---------------------- -------------------- ------------------------------------------------------------ ------------------------------------------------------------
6bd2d3d7     typeid/rosa-seaplane                 ROSAENG-143               us-east-1    ready                  2026-03-19T10:14:23Z https://thfvcunmr3.execute-api.us-east-1.amazonaws.com/prod  https://abc123xyz.execute-api.us-east-1.amazonaws.com/prod

To clear list: rm .ephemeral-envs
```

## Shell Access

Opens an interactive shell pre-configured with regional AWS credentials to interact directly with the API Gateway.

```bash
# Interactive — fzf picker for environment selection
make ephemeral-shell

# Explicit
make ephemeral-shell ID=6bd2d3d7
```

Example:

```
Resolving base credentials...
Fetching GitHub token from Secrets Manager...

ROSA Seaplane shell

API Gateway: https://thfvcunmr3.execute-api.us-east-1.amazonaws.com/prod
Region:      us-east-1

Example commands:
  awscurl --service execute-api https://thfvcunmr3.execute-api.us-east-1.amazonaws.com/prod/api/v0/live

[root@df2f729c21c2 /]# awscurl --service execute-api https://thfvcunmr3.execute-api.us-east-1.amazonaws.com/prod/api/v0/live
{"status":"ok"}
```

## Explore the Platform API locally

The [local console](http://127.0.0.1:8282/) requires Go, Make and a sibling checkout of [rosa-seaplane-api](https://github.com/openshift-online/rosa-seaplane-api). Set `SEAPLANE_API_DIR` if the API checkout is elsewhere.

[Build the Seaplane CLI](../README.md#local-platform-api-console) and export `ROSA_CLI_BIN` with its absolute path, or leave it unset to use the first `rosa` on `PATH`. All three launchers check that the selected CLI accepts `--seaplane-url` for `rosa create kubeconfig` before setting up AWS credentials. If the check fails, startup stops. Otherwise the console uses that same binary for infrastructure creation and terminal access.

From the root of `rosa-seaplane`, choose a target.

| Command                             | Default customer         |
| ----------------------------------- | ------------------------ |
| `make int-openapi-ui`               | `rrp-int-customer`       |
| `make stage-openapi-ui`             | `rrp-stage-customer`     |
| `make ephemeral-openapi-ui ID=1234` | `rrp-ephemeral-customer` |

Replace `1234` with a ready environment ID from `make ephemeral-list`. Omitting `ID` requires `fzf`, even when the picker automatically selects a single ready environment. The launcher reads the signing region and API Gateway URL from `.ephemeral-envs`. Environments without a Platform API endpoint cannot run the console.

The shared customers require `jq`, `uv`, a valid Kerberos ticket for SAML refresh and a sibling checkout of `rosa-seaplane-internal`. Ephemeral environments use the shared customer from the `us-east-1` entry in the `eph-dev` account file, including when the API runs in another region. If you set `RRP_AWS_PROFILES_PRESET`, the ephemeral launcher requires your own profile and account ID as shown below.

To use **your own AWS account**, add both `CUSTOMER_PROFILE` and `CUSTOMER_ACCOUNT_ID` to any command, for example `make stage-openapi-ui CUSTOMER_PROFILE=my-profile CUSTOMER_ACCOUNT_ID=123456789012`. Replace both values with your own. This skips shared account setup. The console checks the account with STS before starting. Managing clusters and OIDC configs requires enrollment and Cedar grants. Where AWS discovery is enabled, [Account → VPCs](http://127.0.0.1:8282/account#vpcs) uses IAM directly and requires a registered installer role to list VPCs.

Check the endpoint and caller ARN in the header. Open [Account](http://127.0.0.1:8282/account) to list OIDC configs or manage DNS reservations. To investigate an access denial, open [Access → Attachments](http://127.0.0.1:8282/access#attachments) and select **My caller**. Listing attachments requires its own grants. [Features](http://127.0.0.1:8282/features) lists all console controls and their limitations.

In [Clusters](http://127.0.0.1:8282/), select a cluster or node pool to inspect its saved configuration, raw JSON and rendered HyperShift snapshot. Choose **Edit** to review a PATCH or **Create cluster** on the cluster list to generate a POST. Use **Edit JSON** to adjust the request, then **Review request** to check the body and target. Confirming sends a real write. Provisioning also requires the [AWS network and IAM prerequisites](hostedcluster-provisioning.md).

Open [API Explorer](http://127.0.0.1:8282/swagger) to try operations from the local OpenAPI spec. To test connectivity, expand **GET /live**, select **Try it out**, then **Execute**. This sends the request immediately. Stop the server with Ctrl+C.

## Bastion Access

Connect to a bastion ECS task to access the Kubernetes API of the ephemeral environment's Regional Cluster (RC) or Management Cluster (MC). The bastion runs inside the cluster's VPC and has `kubectl` pre-configured with cluster-admin access.

> ⚠️ _Bastion must be enabled in your environment config (`enable_bastion: true` in `defaults.yaml`). The default ephemeral preset already has it enabled._

```bash
# Regional Cluster bastion
make ephemeral-bastion-rc

# Management Cluster bastion
make ephemeral-bastion-mc

# Explicit environment selection
make ephemeral-bastion-rc ID=6bd2d3d7
```

This resolves AWS credentials, starts a bastion ECS task if none is running, waits for the execute command agent, and drops you into an interactive shell on the bastion. From there you can run `kubectl` commands against the cluster:

```
==> Bastion task ready
    ECS cluster: eph-f16cec-regional-bastion
    Task ID:     683c1f0af6ae4e1bba3552f2c8215bd3

==> Connecting to bastion...

bash-5.2# kubectl get nodes
NAME                          STATUS   ROLES    AGE   VERSION
ip-<node-ip>.ec2.internal    Ready    <none>   2h    v1.31.4-eks-aeac579
```

The bastion task stays running until explicitly stopped or until the environment is torn down (teardown automatically cleans up running bastion tasks).

## Port Forwarding

Forward ports from cluster-internal services to your local machine through the bastion, without needing an interactive shell. This is useful for accessing ArgoCD and Prometheus UIs directly in your browser.

> ⚠️ _Bastion must be enabled in your environment config (`enable_bastion: true` in `defaults.yaml`). The default ephemeral preset already has it enabled._

### Interactive service selection

```bash
# Select services interactively (fzf multi-select) — Regional Cluster
make ephemeral-port-forward-rc

# Select services interactively — Management Cluster
make ephemeral-port-forward-mc

# Explicit environment selection
make ephemeral-port-forward-rc ID=6bd2d3d7
```

### Forward all services at once

```bash
# Forward all available services — Regional Cluster
make ephemeral-port-forward-rc-all

# Forward all available services — Management Cluster
make ephemeral-port-forward-mc-all
```

Available services per cluster type:

| Service      | RC  | MC  | Local address          |
| ------------ | --- | --- | ---------------------- |
| ArgoCD       | yes | yes | https://localhost:8443 |
| Prometheus   | yes | yes | http://localhost:9090  |
| Thanos Query | yes | no  | http://localhost:10902 |
| Thanos Ruler | yes | no  | http://localhost:10903 |
| Loki         | yes | no  | http://localhost:13100 |
| Alertmanager | yes | no  | http://localhost:9093  |
| Grafana      | yes | no  | http://localhost:3000  |

The command fetches the ArgoCD admin password automatically and prints it to the terminal. Port forwards remain active until you press `Ctrl+C`.

Prerequisites: `aws`, `fzf`, and `lsof` must be in `PATH`.

## Run E2E Tests

Use the environment’s Make target to run the Prow suites against an existing deployment:

```bash
make ephemeral-e2e ID=6bd2d3d7  # omit ID for the interactive picker
make int-e2e
make stage-e2e
```

The local CI container runs the same `rosa-seaplane-e2e-env` and `rosa-seaplane-e2e-run` commands as Prow. Integration tracks main and stage follows the promoted commit. For an ephemeral environment the launcher uses the regional pipeline’s deployed commit and the endpoints recorded at provision time. Integration and stage use the configured platform API URL (`API_URL` overrides it) and read the monitoring and ZOA endpoints from Terraform state. The runner executes hooks and suites from the selected deployment or fork with the local RC, MC, and customer profiles.

By default the runner executes `api zoa rosa-cli monitoring lifecycle` in parallel. The lifecycle and ROSA CLI suites create real resources in the selected environment. Use `E2E_SUITES` to select which ones run:

```bash
make ephemeral-e2e ID=6bd2d3d7 E2E_SUITES="api monitoring"
make ephemeral-e2e ID=6bd2d3d7 E2E_SUITES=zoa
make ephemeral-e2e ID=6bd2d3d7 E2E_SUITES=zoa E2E_SUITE_ENV=ZOA_E2E_TARGET=test-e2e-smoke
```

The ZOA suite tests the deployed Lambdas. See the [ZOA suite guide](https://github.com/openshift-online/rosa-seaplane-zoa/blob/main/docs/e2e-testing.md) for coverage.

To run suite code from a fork, set `E2E_SRC_<repo key>=<git URL>@<branch or commit>` inside `E2E_SUITE_ENV`. Use the key from the [suite repo registry](../ci/e2e-hooks/suite-repos.yaml). For example, `zoa` selects the ZOA repo and `api` selects the repo that owns the API, monitoring, and lifecycle suites. The override selects test code for the existing deployment.

```bash
make int-e2e E2E_SUITES=api \
  E2E_SUITE_ENV='E2E_SRC_api=https://github.com/my-fork/rosa-seaplane-api.git@my-branch'

make stage-e2e E2E_SUITES=zoa \
  E2E_SUITE_ENV='E2E_SRC_zoa=https://github.com/my-fork/rosa-seaplane-zoa.git@my-branch'
```

`E2E_REPO` and `E2E_REF` are shortcuts for overriding the API suite repo.

On ephemeral runs the before-suites hook opens an SSM tunnel to regional Alertmanager and checks its health. Look for `ALERTMANAGER_FORWARD_OK` in the runner output. The suites reach the tunnel at `http://127.0.0.1:9093` inside the container, and the after-suites hook closes it. Integration and stage skip automatic forwarding. To enable silence assertions there, supply a container-reachable URL through `E2E_SUITE_ENV='E2E_ALERTMANAGER_URL=...'`.

`E2E_SUITE_ENV` accepts one `KEY=VALUE` per line. `E2E_SUITE_TIMEOUT` defaults to `1h` per suite. The wrapper prints a fresh artifact directory for each run under `.ephemeral-artifacts/`. Set `ARTIFACT_DIR` to choose its parent. Each suite writes its own `suite.log` and test artifacts there. Locally generated AWS role credentials last one hour, including setup time.

## Dump Environment

Collect Kubernetes diagnostic logs (`oc adm inspect`) and PostgreSQL database state from the RC and/or MC clusters in an ephemeral environment. Data is gathered by the log-collector ECS Fargate task, uploaded to S3, and downloaded locally.

For the RC, this also dumps the `kubernetes_resources` table from Aurora PostgreSQL — producing a tabular summary (`resource-summary.txt`) and per-resource JSON files under `db-state/resources/<Kind>/<name>.json`.

```bash
# Collect from both RC and all MCs
make ephemeral-dump-env

# Collect from RC only
make ephemeral-dump-env CLUSTER=rc

# Collect from MCs only
make ephemeral-dump-env CLUSTER=mc

# Explicit environment selection
make ephemeral-dump-env ID=6bd2d3d7
```

Output is written to `/tmp/<eph-prefix>-logs-<timestamp>/`. The RC output includes a `db-state/` subdirectory with the database dump. In CI, data is automatically collected with `S3_ONLY=true` — results are left in S3 (to avoid publishing sensitive data) and the S3 URIs are printed for manual retrieval — in two cases:

- **e2e test failure** (`ci/e2e-hooks/after-suites.sh`) — dumps the RC and all MCs.
- **provision failure** (`ci/ephemeral-provider`) — dumps the RC only, so an in-cluster failure (e.g. platform-api never becoming ready) can be diagnosed when the pipeline logs alone are not enough.

> ⚠️ _Bastion must be enabled in your environment config (`enable_bastion: true` in `defaults.yaml`). The default ephemeral preset already has it enabled._

## Resync

The ephemeral environment runs from an ephemeral-provider managed clone of your branch. If you push additional changes to your remote branch after provisioning (e.g. updating a Helm chart or Terraform module), the environment won't pick them up automatically — you need to resync so the cloned branch is updated and ArgoCD syncs the changes.

Resync also re-applies the environment config, so changes to `.ephemeral-env/` are picked up alongside code changes.

```bash
# Interactive — fzf picker for environment selection
make ephemeral-resync

# Explicit
make ephemeral-resync ID=6bd2d3d7
```

## ZOA

[Zero Operator Access](https://github.com/openshift-online/rosa-seaplane-zoa) is how you operate a running environment from your laptop: discover deployments and targets, start audited boundary sessions, and run trusted actions from inside the boundary. Use it after [provision](#provision) (and [resync](#resync) when you change ZOA images, Terraform, or invoker trust on your branch).

1. Request ZOA operator roles in app-interface (see onboarding in the internal repo).
2. `rh-aws-saml-login` into the central account for dev — [ZOA operator access](https://github.com/openshift-online/rosa-seaplane-internal/blob/main/docs/onboarding/zoa-operator-access.md) in the `rosa-seaplane-internal` sibling repo lists resolved commands per environment.
3. Build or install the `zoa` CLI from [rosa-seaplane-zoa](https://github.com/openshift-online/rosa-seaplane-zoa).

```bash
zoa deployments
zoa targets <deployment-id>
zoa session start <deployment-id> <target-id> --reason <JIRA-or-PD>
```

## Swap Branch

Redirect a running environment to a different branch or fork without tearing it down and reprovisioning. The environment identity (and its managed CI branch) is preserved — only the source branch being tracked changes. After swapping, a resync runs automatically to apply the new branch.

```bash
# Interactive — fzf pickers for environment and branch selection
make ephemeral-swap-branch

# Explicit — swap to a branch on the same repo
make ephemeral-swap-branch ID=6bd2d3d7 NEW_BRANCH=my-other-feature

# Explicit — swap to a branch on a different fork
make ephemeral-swap-branch ID=6bd2d3d7 NEW_BRANCH=my-feature NEW_REPO=my-fork/rosa-seaplane
```

> ⚠️ _Ensure the new branch is pushed to the remote before swapping — the environment is built from the remote ref._

## Tear Down

```bash
# Interactive — fzf picker for environment selection
make ephemeral-teardown

# Explicit
make ephemeral-teardown ID=6bd2d3d7
```

Teardown destroys using whatever is already on the ephemeral CI branch; it does not pull from your feature branch.

The RC and all MC destroy executions start before waiting, so cluster destruction runs concurrently. The command waits for every execution to succeed before deleting cluster pipelines/projects and shared bootstrap resources.

If destroy failed and you pushed a fix on your feature branch, resync the CI branch from that branch and then destroy (do not use `make ephemeral-resync` — that runs apply):

```bash
make ephemeral-teardown ID=6bd2d3d7 RESYNC=1
```

## Further Reading

- [ci/ephemeral-provider/README.md](../ci/ephemeral-provider/README.md) -- ephemeral provider internals
- [SRE UI Access — Integration](sop/sre-ui-access.md) -- accessing Grafana, ArgoCD, Prometheus, Thanos, and Loki in the integration environment
