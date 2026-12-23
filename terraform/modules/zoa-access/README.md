# ZOA Access module (RC only)

Session control plane: Access Lambda (`HANDLER_MODE=access`), Function URL (IAM auth), central-trusted invoker role, deployment discovery SSM in the **Central account** at `/zoa/deployments/<deployment_name>` (**primary + replica** SSM regions from regional-cluster config).

## Access Lambda execution role (split with `zoa-lambda`)

One IAM role in AWS; two Terraform owners by design (apply order, not naming hacks):

| Layer                      | Module                                                         | What it manages                                                                                                                                                                 |
| -------------------------- | -------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **Role shell**             | `zoa-lambda` (`access-trust-role.tf`, RC `target_type = "rc"`) | `aws_iam_role` with Lambda trust only. Boundary `boundary-access` / `exec-scoped` roles trust this **ARN** in the same module.                                                  |
| **Permissions + function** | **`zoa-access`** (this module)                                 | Inline policies (DynamoDB sessions/audit, ECS RunTask, STS to boundary roles, SSM, KMS, ECR), `AWSLambdaBasicExecutionRole`, `aws_lambda_function`, Function URL, invoker role. |

RC stack order: `module.zoa_lambda` → `module.zoa_access` (one-way; no constructed IAM ARNs).

Inputs **`lambda_execution_role_arn`** and **`lambda_execution_role_name`** come from **`module.zoa_lambda`** outputs.

On **destroy**, this module is removed first (function + policies), then `zoa-lambda` removes the role shell.

MC stacks do **not** call this module; MC boundary trust uses **`zoa_access_lambda_role_arn`** from RC Terraform state (read by `provision-infra-mc.sh` after RC apply). RC Access STS `AssumeRole` uses per-MC account id + `*-zoa-boundary-*` role name patterns from `management_clusters`.

## Session policy env (Access Lambda)

| Module input                   | Access Lambda env              | Purpose                                                                                                       |
| ------------------------------ | ------------------------------ | ------------------------------------------------------------------------------------------------------------- |
| `session_max_duration_hours`   | `SESSION_MAX_DURATION_HOURS`   | Default **`deadline`** written at `session start`                                                             |
| `session_idle_timeout_seconds` | `SESSION_IDLE_TIMEOUT_SECONDS` | Passed into boundary task env for MOTD (`ZOA_SESSION_IDLE_TIMEOUT_SECONDS`); same value as Worker idle reaper |

**Stale `creating`** reaper tuning (`SESSION_STALE_CREATING_SECONDS`) is **Worker-only** — see [`../zoa-lambda/README.md`](../zoa-lambda/README.md#boundary-session-reaper-worker). Reaper behavior: [session reaper](https://github.com/openshift-online/rosa-seaplane-zoa/blob/main/docs/boundary/session-reaper.md).

## Approval directory env (Access Lambda)

Same bucket convention and env names as [`../zoa-lambda/approval-directory.tf`](../zoa-lambda/approval-directory.tf). Root UIDs from pipeline central SSM.

| Module input / local                                                                    | Access Lambda env                 |
| --------------------------------------------------------------------------------------- | --------------------------------- |
| `zoa_approval_directory_central_account_id` (+ fixed `us-east-1` in module bucket name) | `ZOA_APPROVAL_DIRECTORY_BUCKET`   |
| _(fixed)_                                                                               | `ZOA_APPROVAL_DIRECTORY_KEY`      |
| `zoa_approval_root_approver_uids`                                                       | `ZOA_APPROVAL_ROOT_APPROVER_UIDS` |

See also [`../zoa-lambda/README.md`](../zoa-lambda/README.md).
