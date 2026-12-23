# ZOA per-VPC Lambda Module

Deploys ZOA Lambda functions (API + Worker) and **ZOA Boundary** (ECS Fargate) into a target VPC with direct EKS API access. One module per RC or MC cluster avoids a Terraform dependency cycle between API Lambda and boundary.

## Architecture

- **API Lambda** — Function URL with native Go streaming. Handles CLI requests and sync TA execution.
- **Worker Lambda** — Standard handler. Handles reconciler, GC, reaper (EventBridge-scheduled) and async TA execution (self-invoked from reconciler).
- **Boundary ECS** — Audited SRE sessions via ECS Exec; task env uses this module's API Function URL.
- **RC only:** shell IAM role for the ZOA Access Lambda (`aws_iam_role.access_lambda`); `module.zoa-access` attaches policies and the function. Boundary trust policies reference that role's ARN in this module.

Terraform layout: `main.tf` (Lambda + SSM), `approval-directory.tf` (conventional central bucket + SSM root UIDs → `ZOA_APPROVAL_*` on **API** env only + `s3:GetObject` on shared `aws_iam_role.lambda`), `boundary-*.tf`, `access-trust-role.tf`. **Access** (`HANDLER_MODE=access`, RC `module.zoa-access`) uses the same env names and S3 IAM on `aws_iam_role.access_lambda` — see [`../zoa-access/approval-directory.tf`](../zoa-access/approval-directory.tf). Pipeline buildspecs load `/infra/zoa/approval-directory/root_approver_uids` with regional platform / `enable_zoa` (`provision-infra-rc.sh` / `provision-infra-mc.sh`).

### Access execution role vs `zoa-access`

| In `zoa-lambda`                                         | In `zoa-access`                                         |
| ------------------------------------------------------- | ------------------------------------------------------- |
| `access-trust-role.tf`: IAM role + Lambda service trust | Inline IAM policies (DynamoDB, ECS, STS, SSM, KMS, ECR) |
| Outputs `access_lambda_role_arn` / `name`               | `aws_lambda_function`, Function URL, invoker role       |

Session permissions stay in `zoa-access` so apply/destroy order stays one-way. See [`../zoa-access/README.md`](../zoa-access/README.md).

## Usage

Called once per VPC: once for the Regional Cluster (RC) and once per Management Cluster (MC).

```hcl
module "zoa_lambda" {
  source = "../modules/zoa-lambda"

  cluster_id                = "eph-abc123-regional"
  target_type         = "rc" # or "mc" for management-cluster ZOA
  lambda_image_uri          = "123456789.dkr.ecr.us-east-1.amazonaws.com/zoa-lambda:abc123"
  job_image_uri             = "123456789.dkr.ecr.us-east-1.amazonaws.com/zoa-runner:abc123"
  private_subnet_ids        = module.vpc.private_subnet_ids
  cluster_security_group_id = module.eks.cluster_security_group_id
  eks_cluster_endpoint      = module.eks.cluster_endpoint
  eks_cluster_ca            = module.eks.cluster_certificate_authority_data
  eks_cluster_name          = module.eks.cluster_name
  dynamodb_table_name       = module.zoa.table_name
  audit_table_name          = module.zoa.audit_table_name
  artifact_bucket_name      = module.zoa.artifact_bucket_name
  artifact_bucket_arn       = module.zoa.artifact_bucket_arn
  kms_key_arn               = module.zoa.kms_key_arn
  uploader_role_arn         = module.zoa.uploader_role_arn
  vpc_id                    = module.vpc.vpc_id
  boundary_image            = var.zoa_boundary_image
  deployment_name           = var.deployment_name
  sessions_table_name       = module.zoa.sessions_table_name
  breakglass_table_name     = module.zoa.breakglass_table_name
  targets_ssm_prefix        = "/zoa/targets/${var.deployment_name}"
  # MC only (from RC terraform output zoa_access_lambda_role_arn):
  # access_lambda_role_arn  = var.zoa_access_lambda_role_arn
  # data_access_role_arn    = var.zoa_data_access_role_arn
}
```

After apply, wire **`module.zoa_access`** with boundary outputs and `access_lambda_role_*` from **`module.zoa_lambda`** (RC only).

## Cross-Account (MC → RC)

MC deployments set `data_access_role_arn` to assume a role in the RC account for DynamoDB and S3 access. The data layer always lives in the RC account.

RC target metadata uses `aws_ssm_parameter.zoa_target` when `targets_ssm_prefix` is set (RC regional-cluster only). MC stacks omit that variable; MC targets use the **Provision-McZoaTargetSSM** pipeline stage (`mc-zoa-target-ssm-provisioning`).

### MC-only: `access_lambda_role_arn`

When `target_type = "mc"`, set `access_lambda_role_arn` to the RC output `zoa_access_lambda_role_arn` (from `module.zoa_lambda` on the regional stack). MC boundary IAM trusts that role so the RC Access Lambda can `AssumeRole` and `RunTask` in the MC account. On apply, `scripts/buildspec/provision-infra-mc.sh` polls RC Terraform state for this ARN (with OIDC, KMS, and related outputs).

### `terraform destroy` (MC)

Destroy still evaluates the full module graph, including `access_lambda_role_arn` validation for `target_type = "mc"`. If RC state is already gone, the MC buildspec exports placeholder values for destroy-only runs so `terraform destroy` can complete — see `provision-infra-mc.sh` when `DELETE_FLAG=true`.

### Reserved concurrency

| Variable                    | Production default | Notes                                                                |
| --------------------------- | ------------------ | -------------------------------------------------------------------- |
| `lambda_api_concurrency`    | 50                 | **-1** = unreserved account pool; **≥ 1** = reserved; **0** disables |
| `lambda_worker_concurrency` | 10                 | Production: reconciler + fan-out cap (see ADR self-invocation).      |

Ephemeral config sets API and Worker to **-1** (`config/ephemeral/defaults.yaml`).

## Timeout Hierarchy

```
Lambda hard timeout (300s) > Code-level deadline (env var) > Per-TA TimeoutSeconds
```

All deadlines are tunable via environment variables without code change. For async TAs, the reconciler adds `ASYNC_SCHEDULING_OVERHEAD_SECONDS` (default 180s) to account for GSI propagation + reconciler cadence + Job scheduling.

## Boundary session reaper (Worker)

The Worker **`reaper`** route (EventBridge, typically every 5 minutes) enforces three policies in order: **deadline**, **stale `creating`**, **idle**. Behavior and `stop_reason` values: [rosa-seaplane-zoa session reaper](https://github.com/openshift-online/rosa-seaplane-zoa/blob/main/docs/boundary/session-reaper.md).

| Module input (`variables.tf`)    | Worker Lambda env                | Source in `config/defaults.yaml` (regional_cluster) |
| -------------------------------- | -------------------------------- | --------------------------------------------------- |
| `session_idle_timeout_seconds`   | `SESSION_IDLE_TIMEOUT_SECONDS`   | `zoa_boundary_session_idle_timeout_seconds`         |
| `session_stale_creating_seconds` | `SESSION_STALE_CREATING_SECONDS` | `zoa_boundary_session_stale_creating_seconds`       |

Session **max duration** (`SESSION_MAX_DURATION_HOURS` at Access on `session start`) is configured in **`zoa-access`**, not on the Worker. Runtime env catalog: [ZOA implementation — pkg/config](https://github.com/openshift-online/rosa-seaplane-zoa/blob/main/docs/platform/implementation.md#pkgconfig--environment-configuration).

## Approval directory env (API + Worker)

Central SSM `root_approver_uids` + conventional bucket name → **API** `environment` merge when wired (not Worker). **Access** uses the same env names from [`../zoa-access/approval-directory.tf`](../zoa-access/approval-directory.tf).

| Module input / local                                                                    | API Lambda env                                                                                               |
| --------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------ |
| `zoa_approval_directory_central_account_id` (+ fixed `us-east-1` in module bucket name) | `ZOA_APPROVAL_DIRECTORY_BUCKET` (`rosa-seaplane-zoa-approval-directory-<id>-us-east-1-an`, account-regional) |
| _(fixed)_                                                                               | `ZOA_APPROVAL_DIRECTORY_KEY` (`directory.json`)                                                              |
| `zoa_approval_root_approver_uids`                                                       | `ZOA_APPROVAL_ROOT_APPROVER_UIDS`                                                                            |

## EKS Access

Currently uses `AmazonEKSClusterAdminPolicy` via EKS access entry. Future: fine-grained ClusterRole + Role via Terraform Kubernetes provider (blocked by CodeBuild private networking constraints).
