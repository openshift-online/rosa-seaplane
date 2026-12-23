# Zero Operator Access (ZOA) — Architecture

**Last Updated Date**: 2026-12-01

## Summary

ZOA ensures that operators have **no persistent, interactive, or unaudited access** to customer infrastructure. Operators **start a boundary session** (audited shell in the target VPC), then run **Trusted Actions** (`zoa action run`) or **break-glass** (`kubectl` / `aws` via time-boxed profiles) from inside that environment — never from the laptop. State and audit live in a regional serverless plane (Lambda, DynamoDB, S3, EventBridge).

ZOA is independent of the Regional Cluster's Platform API or any Kubernetes workload — the tool to fix the platform does not depend on the platform being healthy.

> For code-level architecture details (execution flows, SA isolation, streaming adapter, TA development), see the [ZOA repository documentation](https://github.com/openshift-online/rosa-seaplane-zoa/blob/main/README.md).

## Context

- **Problem Statement**: Traditional managed-service operations require operators to have standing access (kubeconfig, IAM roles, bastion hosts). This creates unaudited access paths, persistent credentials, no accountability, and compliance gaps. FedRAMP requires complete audit trails for all privileged operations.
- **Failure Domain Minimization**: The tool used to fix the platform must not depend on the platform being healthy. The **TA execution path** (the common case) has 3 failure domains — all AWS-managed: Lambda, DynamoDB, EKS API server. The **session path** (operator access) adds ECS Fargate — also AWS-managed. No custom Kubernetes controller workloads in the critical path **(for sync TAs)**; async TAs add short-lived `zoa-runner` Jobs on the target cluster. Lambdas and ECS tasks deploy per-VPC to isolate failure domains — one cluster's ZOA outage cannot cascade to another.
- **Constraints**: **Lambda** container images are pulled from ECR (mirrored from the CI registry); `zoa-runner` and `zoa-boundary` use source-registry image refs on EKS/ECS. Function URLs require IAM auth; cross-account access must use STS AssumeRole; all data encrypted at rest (KMS).
- **Assumptions**: Each target VPC has an EKS cluster reachable from the Lambda's subnet. DynamoDB is the shared state store (regional, in RC account). CLI authenticates via SigV4.

## Architecture

### Operator model (three pillars)

Production work is **boundary-first**: every path begins on the laptop with session management, continues in an ephemeral **boundary** task (ECS Exec), then uses **Trusted Actions** for repeatable automation and **break-glass** for scoped stock `kubectl` / `aws` when a TA is not the right tool. There is no supported workflow that grants standing cluster credentials on the laptop.

| Pillar              | Status  | Platform role                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                       |
| ------------------- | ------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **Boundary**        | Shipped | Audited entry point — `zoa session start` / join; tools and shell in target VPC                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                     |
| **Trusted Actions** | Shipped | Declarative, RBAC-scoped operations via `zoa action run` **from inside the boundary**                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                               |
| **Break-glass**     | Shipped | Scoped emergency `kubectl` / AWS from the boundary only (`request` → `activate` → stock CLIs); profiles in `pkg/breakglass/`. Operator docs: [break-glass README](https://github.com/openshift-online/rosa-seaplane-zoa/blob/main/docs/break-glass/README.md), [execution](https://github.com/openshift-online/rosa-seaplane-zoa/blob/main/docs/break-glass/execution.md), [evidence](https://github.com/openshift-online/rosa-seaplane-zoa/blob/main/docs/break-glass/evidence.md), [approval workflow](https://github.com/openshift-online/rosa-seaplane-zoa/blob/main/docs/platform/approval-workflow.md) (shipped profiles: `approval: none`; peer approve on laptop when catalog requires it — directory coordinates via central SSM, [Seaplane Terraform wiring](#approval-directory--lambda-environment-seaplane-terraform)) |

**Session path** (operator access): laptop → **Access** Lambda → boundary ECS → optional **TA path** below.

**TA path** (mutations and reads): boundary → per-VPC **API** / **Worker** Lambdas → EKS (and AWS APIs where the TA requires them). Sync TAs are the common case; async TAs use Worker + `zoa-runner` Jobs.

Operator guides and CLI detail: [ZOA documentation](https://github.com/openshift-online/rosa-seaplane-zoa/blob/main/docs/README.md). Resolved central `rh-aws-saml-login` targets and app-interface role setup: [rosa-seaplane-internal — ZOA operator access](https://github.com/openshift-online/rosa-seaplane-internal/blob/main/docs/onboarding/zoa-operator-access.md).

### Composite deployment

The pillars above map onto AWS as follows. **Access** is regional (RC account, no VPC). **Boundary** ECS runs in each target VPC. **API** and **Worker** Lambdas (same `zoa-lambda` image, `HANDLER_MODE`) run in each target VPC alongside that boundary.

Three **Lambda personalities** from one container image (`zoa-lambda`), selected by `HANDLER_MODE`:

| Lambda     | Where          | Invoke Mode         | Trigger                             | Purpose                                                                                       | Timeout |
| ---------- | -------------- | ------------------- | ----------------------------------- | --------------------------------------------------------------------------------------------- | ------- |
| **Access** | RC (no VPC)    | `RESPONSE_STREAM`   | Function URL (IAM auth)             | Boundary session lifecycle; Central deployment discovery; RC target registry                  | 30s     |
| **API**    | Per target VPC | `RESPONSE_STREAM`   | Function URL (IAM auth)             | `zoa action run`, break-glass request/activate, sync TAs, streaming responses (boundary only) | 300s    |
| **Worker** | Per target VPC | _(no Function URL)_ | EventBridge Scheduler + self-invoke | Reconciler (1m): TA + break-glass lifecycle; GC (5m): TA + BG hygiene; reaper (5m): sessions  | 300s    |

**Access** (`modules/zoa-access`) serves short HTTP requests from the laptop; `ecs:RunTask` is asynchronous. It resolves **targets** from RC SSM (`TARGETS_SSM_PREFIX`, same `/zoa/targets/<deployment>/…` tree as session start) and **deployments** from Central SSM (`/zoa/deployments/<deployment_name>`). Session **duration**, **stale creating**, and **idle** limits are enforced on the boundary ECS task and the Worker reaper — not by keeping an Access invocation open. **API** and **Worker** (`modules/zoa-lambda`) share VPC networking with the boundary task in that cluster. Reserved concurrency and other operational defaults are environment configuration (not repeated here); see [Configuration](#configuration).

All three modes enter through `lambda.Start()` from `aws-lambda-go`. **Access** and **API** use the same native Function URL streaming adapter (`pkg/lambdahttp`, up to 200MB). **Worker** handles EventBridge and self-invoke JSON events (no Function URL).

#### Availability (sync TA path)

**Composite sync TA availability: 99.95%** (~22 min/month budget). On that path, failure domains are AWS-managed: Lambda (99.95%), DynamoDB (99.999%), and EKS API (99.95%). Starting a **session** additionally depends on Access Lambda and ECS Fargate (99.99%). No `zoa-runner` Jobs sit in the critical path **(for sync TAs)**.

```mermaid
---
config:
  layout: dagre
---
graph TD
    subgraph laptop["SRE Laptop"]
        L["RH VPN → kinit<br/>rh-aws-saml-login (Central)"]
    end

    subgraph rc["RC Account"]
        ACCESS["ZOA Access Lambda<br/>(Function URL, IAM)"]
        STATE["ZOA state<br/><br/>DynamoDB · sessions, executions, break-glass, audit-log<br/>S3 · outputs"]
        subgraph rc_vpc["Target RC VPC"]
            BOUNDARY_RC["ZOA boundary<br/>ECS Fargate + ECS Exec"]
            EB_RC["EventBridge Scheduler"]
            API_RC["API Lambda<br/>(Function URL, streaming)"]
            WORKER_RC["Worker Lambda<br/>(reconciler, GC, reaper)"]
            EKS_RC["RC EKS"]
        end
    end

    subgraph mc["Target MC Account"]
        subgraph mc_vpc["Target MC VPC"]
            BOUNDARY_MC["ZOA boundary<br/>ECS Fargate + ECS Exec"]
            EB_MC["EventBridge Scheduler"]
            API_MC["API Lambda<br/>(Function URL, streaming)"]
            WORKER_MC["Worker Lambda<br/>(reconciler, GC, reaper)"]
            EKS_MC["MC EKS"]
        end
    end

    L -->|"zoa session start (SigV4)"| ACCESS
    ACCESS -->|"sessions, RunTask"| STATE
    ACCESS -->|"ecs:RunTask"| BOUNDARY_RC
    ACCESS -->|"ecs:RunTask (cross-account)"| BOUNDARY_MC

    L -.->|"ECS Exec (session-manager-plugin)"| BOUNDARY_RC
    L -.->|"ECS Exec"| BOUNDARY_MC

    BOUNDARY_RC -->|"zoa action run (SigV4)"| API_RC
    BOUNDARY_MC -->|"zoa action run (SigV4)"| API_MC

    BOUNDARY_RC -->|"break-glass activate"| API_RC
    BOUNDARY_MC -->|"break-glass activate"| API_MC
    BOUNDARY_RC -.->|"kubectl / aws (scoped creds)"| EKS_RC
    BOUNDARY_MC -.->|"kubectl / aws (scoped creds)"| EKS_MC

    EB_RC -->|"1m rec / 5m GC / 5m reaper"| WORKER_RC
    EB_MC -->|"1m rec / 5m GC / 5m reaper"| WORKER_MC

    API_RC --> EKS_RC
    WORKER_RC --> EKS_RC
    API_MC --> EKS_MC
    WORKER_MC --> EKS_MC

    API_RC -->|"read/write"| STATE
    WORKER_RC --> STATE
    API_MC -.->|"cross-account"| STATE
    WORKER_MC -.->|"cross-account"| STATE
```

> For the complete architecture diagram including all component interactions, see the [ZOA README — Architecture](https://github.com/openshift-online/rosa-seaplane-zoa/blob/main/README.md#architecture).

### Authentication & Caller Boundaries

ZOA splits **who may call what** into a **session plane** (laptop → Access → boundary) and an **API plane** (boundary → API for TAs and break-glass, plus Worker for schedules and async work). Humans never authenticate to the Worker; they reach the fleet only after a boundary session exists.

```
Session plane (laptop)                    API plane (inside target VPC)
─────────────────────                     ─────────────────────────────

Central Account → Access invoker role       Boundary ECS task role (RunTask)
        │                                              │
        ▼                                              ▼
Access Function URL (RC, no VPC)            API Function URL (VPC-attached)
        │                                              │
        ▼                                              ▼
Access Lambda                               API Lambda  ◄── Worker (EventBridge / self-invoke)
sessions · targets · RunTask                zoa action run · break-glass · audit · streaming
```

#### ZOA Access Lambda (session plane)

The laptop talks only to **Access** for session lifecycle, deployment discovery (Central SSM), and target lookup (RC SSM) — not to per-VPC API Lambdas and not to Kubernetes. **`zoa action run` is not supported from the laptop.**

1. Authenticate to the Central Account and assume the ZOA Access **invoker** role (same pattern as other Seaplane central roles).
2. `zoa session start <deployment> <target>` — e.g. `zoa session start us-east-1 mc01` (flags `-d`/`-t` for scripts).
3. CLI calls the **Access Function URL** (SigV4; deployment URL/invoker from Central SSM `/zoa/deployments/…`, targets from RC SSM `/zoa/targets/…`).
4. Access Lambda writes the session row, runs `ecs:RunTask` in the target VPC (cross-account for MC), injects `ZOA_API_URL` and session metadata, enables ECS Exec.
5. `zoa session join …` uses **ECS Exec** (`session-manager-plugin`) — not another Lambda hop.

Access resource policy + invoker role constrain **session APIs** (start, join credentials, list, terminate). They do **not** grant TA execution against cluster APIs.

#### Boundary task (audited shell)

The boundary is the handoff between session plane and TA plane. The task role is scoped to that VPC's API Function URL and supporting AWS APIs; it cannot call Access or mutate session rows.

Session logging: container stdout → `/ecs/<cluster_id>/zoa-boundary`; ECS Exec transcripts → `.../zoa-boundary/ssm-sessions` ([session logging](https://github.com/openshift-online/rosa-seaplane-zoa/blob/main/docs/boundary/session-logging.md)). **Session enforcement:** Worker **reaper** (every 5m) runs **deadline**, **stale creating**, then **idle** (see [session reaper](https://github.com/openshift-online/rosa-seaplane-zoa/blob/main/docs/boundary/session-reaper.md)). Lambda env names and defaults: [platform implementation — env config](https://github.com/openshift-online/rosa-seaplane-zoa/blob/main/docs/platform/implementation.md#pkgconfig--environment-configuration) and [timeout tuning — boundary sessions](https://github.com/openshift-online/rosa-seaplane-zoa/blob/main/docs/trusted-actions/timeout-tuning.md#access-lambda-and-boundary-sessions).

#### Per-VPC API Lambda (API plane — interactive)

From the boundary shell only, `zoa action run`, **break-glass** (`request` / `activate` — **not** laptop-side `kubectl`), and audit APIs call the local **API** Function URL (`ZOA_API_URL`, IAM auth). The ECS task role provides SigV4 identity. The API records caller ARN on every request and resolves the human operator via the **identity bridge** (task id → DynamoDB session) for **TA and break-glass** rows. After **activate**, kube profiles use ephemeral `zoa-bg-<requestId>` RBAC; AWS profiles assume standing `zoa-bg-aws-*` roles via STS. Data-plane use correlates in EKS audit and CloudTrail — see [break-glass evidence](https://github.com/openshift-online/rosa-seaplane-zoa/blob/main/docs/break-glass/evidence.md).

#### Worker Lambda (API plane — background)

The **Worker** shares the VPC execution role but has **no Function URL** and no laptop callers. EventBridge triggers reconciler (TA dispatch/poll/timeout/GC **and** break-glass grant expiry + kube RBAC hygiene), catch-up GC, and boundary session reaper. On MC VPCs it reaches RC DynamoDB/S3 via **`zoa-data-access`** (same role assumption as the API execution role).

#### Trust separation

A principal with the **Access invoker** role can call all session APIs allowed by IAM (start, list, join, terminate, history). **Join** and **terminate** are **owner-only**: the Access Lambda compares the SigV4 caller identity to the `operator` stored on the session row. Cross-operator **session history** queries are permitted for holders of the invoker role and are **audited**. A compromised invoker still **cannot** run arbitrary TAs against cluster APIs without a boundary task. A **boundary task role** can reach only its VPC's API Lambda (and what TAs allow on EKS/AWS). **Worker** invocations are not operator-initiated — they extend TA lifecycle after API or schedule events.

### Trusted Actions — sync vs async

Each Trusted Action declares its execution mode. The mode determines how the TA runs and where output is generated (break-glass is always interactive on the API plane — not covered here):

|                       | Sync                                                       | Async                                                                           |
| --------------------- | ---------------------------------------------------------- | ------------------------------------------------------------------------------- |
| **Executor**          | API Lambda (inline in the dispatch request)                | K8s Job (`zoa-runner` container) on target EKS; Worker reconciler monitors Jobs |
| **Output delivery**   | Streamed in Lambda response (up to 200MB) + archived to S3 | Written to S3 by the Job; retrieved via API Lambda streaming (same 200MB limit) |
| **Use case**          | Read operations, quick mutations (seconds)                 | Long-running operations, large outputs, needs its own pod lifecycle             |
| **Timeout**           | Bounded by Lambda timeout (300s)                           | Bounded by K8s Job `activeDeadlineSeconds` (configurable per TA)                |
| **CLI experience**    | Blocks until complete, streams output                      | Returns immediately with execution ID; poll with `zoa action get` or `--wait`   |
| **Output size limit** | 200MB (Lambda streaming)                                   | 200MB (retrieved via API Lambda streaming; S3 stores the full artifact)         |

Both modes create per-execution K8s RBAC (ServiceAccount + Role + RoleBinding) that is destroyed after completion. For `kube-api` scope TAs, the Lambda uses SA impersonation (`rest.ImpersonationConfig`) so the K8s audit log reflects only the declared RBAC — not the Lambda's own broad permissions. For async mode, a scoped STS Secret is also created (S3 upload-only credentials restricted to the execution's prefix via session policy). For `aws-api` scope TAs, dedicated IAM roles (`zoa-aws-read` / `zoa-aws-write`) are assumed per-execution via STS with a session policy scoped to the specific TA's declared permissions.

> For dispatch flow, ephemeral K8s objects, and output paths, see [Trusted Actions — execution](https://github.com/openshift-online/rosa-seaplane-zoa/blob/main/docs/trusted-actions/execution.md).

### Break-glass profiles

Break-glass is **always interactive on the API Lambda** (no Worker dispatch path like async TAs). The **Worker** only reconciles grant expiry and kube RBAC GC after the operator finishes. Terraform provisions standing AWS roles per VPC (`zoa-bg-aws-{read,write,elevated}` in `modules/zoa-lambda/breakglass_iam.tf`); kube scope creates **per-request** RBAC on **activate**.

| Phase        | Where      | Flow                                                                                                                                                                                                                                                                                                                                                                                                                      |
| ------------ | ---------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **Request**  | API        | Boundary `zoa breakglass request <profile> --reason` → DynamoDB row                                                                                                                                                                                                                                                                                                                                                       |
| **Approval** | API/Access | Shipped profiles: `approval: none` (auto-active in same request). Peer flow when catalog requires it — [approval workflow](https://github.com/openshift-online/rosa-seaplane-zoa/blob/main/docs/platform/approval-workflow.md). Seaplane supplies `ZOA_APPROVAL_*` on **API** (RC/MC VPC) and **Access** (RC); see [Approval directory → Lambda environment](#approval-directory--lambda-environment-seaplane-terraform). |
| **Activate** | API        | Boundary `zoa breakglass activate <id>` → STS or kube impersonation                                                                                                                                                                                                                                                                                                                                                       |
| **Use**      | Boundary   | Stock `kubectl` / `aws` with time-boxed creds in the shell                                                                                                                                                                                                                                                                                                                                                                |
| **Expiry**   | Worker     | Reconciler/GC: lifecycle `expired`, tear down `zoa-bg-<requestId>`                                                                                                                                                                                                                                                                                                                                                        |

Every **`zoa breakglass request`** requires **`--reason`** (same accountability model as session start and `zoa action run`). After **activate**, credentials are **time-boxed** (elevated profiles default to a **1h** grant; read/write use longer catalog TTLs). Data-plane use correlates as **`zoa-bg-<request-id>`** in EKS audit and CloudTrail — [evidence](https://github.com/openshift-online/rosa-seaplane-zoa/blob/main/docs/break-glass/evidence.md).

| Profile             | Scope | Type     | Credential after `activate`                                 |
| ------------------- | ----- | -------- | ----------------------------------------------------------- |
| **`kube_read`**     | Kube  | Read     | Impersonated SA + read ClusterRole                          |
| **`kube_write`**    | Kube  | Write    | Impersonated SA + write ClusterRole                         |
| **`kube_elevated`** | Kube  | Elevated | Impersonated SA + elevated ClusterRole; secrets read + exec |
| **`aws_read`**      | AWS   | Read     | STS → ReadOnlyAccess role                                   |
| **`aws_write`**     | AWS   | Write    | STS → ReadOnlyAccess role + infra reboot/stop               |
| **`aws_elevated`**  | AWS   | Elevated | STS → PowerUser with ZOA immutability denies                |

Catalog, restrictions, and authoring: [break-glass README](https://github.com/openshift-online/rosa-seaplane-zoa/blob/main/docs/break-glass/README.md), [authoring](https://github.com/openshift-online/rosa-seaplane-zoa/blob/main/docs/break-glass/authoring.md). Full activate and shell wiring: [execution](https://github.com/openshift-online/rosa-seaplane-zoa/blob/main/docs/break-glass/execution.md).

### Per-VPC Isolation

Each cluster's ZOA is fully independent — Lambdas, boundary ECS, and EventBridge are all VPC-scoped. A failure in one VPC cannot cascade — no cross-VPC networking, no shared control plane in the execution path. Blast radius = 1 cluster.

### Worker reconciler (scheduled)

The **Worker** runs on three EventBridge schedules (reconciler 1m, GC 5m, boundary reaper 5m). Each tick runs **TA**, then **break-glass**, then (on the reaper route only) **sessions** — distinct `pillar` labels in logs (`ta`, `breakglass`, `sessions`).

- **Sync TAs** run entirely in the **API** Lambda during `zoa action run` — the Worker is not on that path.
- **Async TAs**: the API creates the execution record and dispatches the K8s Job; the reconciler polls Job status, applies timeouts, and drives GC of per-execution RBAC and artifacts.
- **Break-glass**: interactive request/activate/credentials run on the **API**; the Worker expires grants, removes `zoa-bg-<id>` kube RBAC after expiry, and orphan-GCs stale SA objects (same reconciler/GC cadence as TA).
- Self-invoke fan-out for `status=approved` **TA** executions supports peer approval when catalog policy requires it; v1 TAs without peer policy auto-dispatch. Break-glass v1 profiles use API auto-approve unless catalog requires peer approval (laptop routes on **Access**). Seaplane wires central directory coordinates to **Access** and **API** only (not Worker) — [Approval directory → Lambda environment](#approval-directory--lambda-environment-seaplane-terraform).

Reconciler, GC, reaper, and any self-invokes share the Worker function's concurrency pool; when the pool is busy, Lambda queues additional invocations until capacity is available.

### DLQ Semantics

The SQS dead-letter queue (SSE-SQS encrypted, 14-day retention) is only effective for the **Worker** Lambda:

- EventBridge and self-invoke are async — failures land in the DLQ after retry exhaustion
- The API Lambda returns errors directly to the caller (429/5xx) — DLQ cannot capture synchronous Function URL failures

### Response Streaming

**Access** and **API** Function URLs use native Go response streaming (`LambdaFunctionURLStreamingResponse`) via `pkg/lambdahttp/`. For the TA plane, the API adapter:

- Converts Function URL events to standard `net/http` requests
- Passes them through the Go HTTP router
- Returns streaming responses up to 200MB (bypasses the 6MB synchronous Lambda limit)
- Uses no external binaries or sidecars (pure Go, UBI-minimal base image)

## Terraform Modules

```
terraform/modules/zoa/          → Regional data layer (one per region, lives in RC account)
                                  DynamoDB, S3, KMS, ECR, IAM roles

terraform/modules/zoa-lambda/   → Per-VPC compute + boundary (one per target VPC: RC + each MC)
                                  Lambdas (API + Worker), ECS Fargate boundary, EventBridge,
                                  SQS DLQ, CloudWatch Logs, EKS access, SSM target registration

terraform/modules/zoa-access/   → Session control plane (RC only)
                                  Access Lambda (Function URL), invoker role, SSM autodiscovery
```

### `modules/zoa/` — Regional Shared Data Layer

| Resource                     | Details                                                                                                                                                                                                                                                                                               |
| ---------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| DynamoDB (executions)        | PK=`executionId`. GSIs: `target-status-index`, `date-bucket-index`. TTL 365d (`DYNAMODB_TTL_DAYS`). On-demand billing, PITR (non-ephemeral), deletion protection (non-ephemeral).                                                                                                                     |
| DynamoDB (audit)             | PK=`accountId`, SK=`timestamp`. GSI: `date-bucket-index`. TTL 365d. Every audited API call.                                                                                                                                                                                                           |
| DynamoDB (boundary sessions) | PK=`sessionId`. GSIs: `task-id-index` (identity bridge), `target-status-index` (reaper, per `targetCluster`), `date-bucket-index` (list/history). TTL 365d. See `terraform/modules/zoa/dynamodb.tf`.                                                                                                  |
| DynamoDB (break-glass)       | PK=`requestId`. GSIs: `target-status-index`, `date-bucket-index`. TTL 365d. Grant lifecycle (`pending` → `active` → `expired` / `denied`); Worker hygiene for expired kube grants.                                                                                                                    |
| S3 bucket                    | `{regional_id}-zoa-outputs-{account_id}`. KMS-SSE, versioning, lifecycle (Intelligent-Tiering 30d, expire 365d). Stores output.json and execution.log per execution.                                                                                                                                  |
| KMS key                      | Symmetric CMK for DynamoDB, S3, boundary + Lambda CloudWatch Logs, ECS Exec session encryption. Key policy: Lambda, `zoa-aws-*`, `zoa-boundary-*`, and CloudWatch Logs service (RC + cross-account MC). See `modules/zoa/kms.tf`.                                                                     |
| ECR repository               | **Lambda image only** (`zoa-lambda`), mirrored from Quay via skopeo in `modules/zoa`. Runner and boundary images are referenced by tag from the source registry (Konflux/Quay), not stored in this ECR repo. Lifecycle retains last 20 lambda images. Cross-account pull policy scoped to MC OU path. |
| IAM: zoa-uploader            | Scoped `s3:PutObject` + `kms:GenerateDataKey` for async runner K8s Jobs. Assumed via STS from runner pods.                                                                                                                                                                                            |
| IAM: zoa-data-access         | Cross-account role in the RC account for MC `*-zoa-lambda` execution roles. Trust is constrained by **Organizations path** (`mc_ou_path`) **and** `aws:PrincipalArn` matching `arn:aws:iam::*:role/*-zoa-lambda` — only ZOA Lambda roles under the MC OU may assume it (not a blanket OU principal).  |

### `modules/zoa-lambda/` — Per-VPC Compute + Boundary

Each target VPC (RC and every MC) gets one instance of this module. It deploys the **TA plane** (API + Worker Lambdas) and the **boundary** (ECS Fargate) in a single apply graph so they share VPC, security groups, and CloudWatch config.

**TA plane (Lambdas)**

| Resource                    | Details                                                                                                                                                                                                                                                             |
| --------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| API Lambda                  | Function URL (`AWS_IAM` auth type), invoke mode `RESPONSE_STREAM`, x86_64 container from ECR, VPC-attached to private subnets, 512MB memory.                                                                                                                        |
| Worker Lambda               | No Function URL. EventBridge-triggered + self-invoke. Same image, VPC, memory.                                                                                                                                                                                      |
| IAM execution role (shared) | Single role for API + Worker in the VPC. **RC**: direct DynamoDB/S3 in the RC account. **MC**: same APIs after **STS AssumeRole** to `zoa-data-access` in RC. Plus EKS access, TA-scoped `zoa-aws-*` roles, uploader assume, self-invoke, CloudWatch Logs.          |
| IAM: zoa-aws-read           | Per-TA scoped role for AWS read operations (EKS DescribeCluster, EC2 DescribeInstances/VPCs/Subnets/SecurityGroups). Assumed per-execution via STS.                                                                                                                 |
| IAM: zoa-aws-write          | Per-TA scoped role for AWS write operations. Grows incrementally as write TAs are added.                                                                                                                                                                            |
| IAM: break-glass (kube/aws) | Standing `zoa-bg-aws-{read,write,elevated}` roles (RC only for write mutations policy). API assumes into these per grant; kube scope provisions ephemeral `zoa-bg-<requestId>` RBAC on activate.                                                                    |
| SQS DLQ                     | Dead letters for Worker async failures. SSE-SQS, 14-day retention. One per Lambda pair.                                                                                                                                                                             |
| EKS access entry            | Grants Lambda execution role access to target EKS cluster with a Kubernetes group for RBAC binding.                                                                                                                                                                 |
| Security group              | Egress to EKS API (443) and AWS service endpoints. No inbound rules (Function URL handles ingress).                                                                                                                                                                 |
| EventBridge Scheduler       | Three schedules on Worker: reconciler (1m), GC (5m), boundary reaper (5m). TA self-invoke (when used) is Lambda-to-Lambda, not a fourth schedule. Lambdas require `EXECUTION_TABLE`, `SESSIONS_TABLE`, and `BREAKGLASS_TABLE`; reaper uses sessions + boundary ECS. |

**Boundary (ECS Fargate)**

| Resource                      | Details                                                                                                                                                                                                                                                                                                  |
| ----------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| ECS cluster + task definition | Fargate `zoa-boundary` image, ECS Exec enabled, shared regional ZOA CMK (`kms_key_arn`).                                                                                                                                                                                                                 |
| CloudWatch Logs               | `/ecs/<cluster_id>/zoa-boundary` + `.../ssm-sessions` (KMS via regional CMK; **365d** retention — `max(365, boundary_log_retention_days)`). API/Worker Lambda log groups: 365d. See [session logging](https://github.com/openshift-online/rosa-seaplane-zoa/blob/main/docs/boundary/session-logging.md). |
| Bedrock IAM                   | Boundary task role gets `bedrock:InvokeModel` (`modules/zoa-lambda`). Model marketplace agreements and account budgets are provisioned at **account bootstrap**, not in regional/MC cluster pipelines.                                                                                                   |
| SSM target registration       | RC: `zoa-lambda` when `targets_ssm_prefix` is set. MC: `mc-zoa-target-ssm-provisioning` (pipeline stage). CLI autodiscovery via `/zoa/targets/<deployment>/`.                                                                                                                                            |

**RC-only resources**

| Resource                     | Details                                                                                                                                                  |
| ---------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Access Lambda execution role | `aws_iam_role.access_lambda` — trust target for boundary-access and exec-scoped roles. Policies and Access Lambda function live in `modules/zoa-access`. |

Operator workflows: [ZOA repo — Boundary](https://github.com/openshift-online/rosa-seaplane-zoa/blob/main/docs/boundary/architecture.md).

### `modules/zoa-access/` — Session Control Plane (RC only)

| Resource       | Details                                                                                                                                                                                                                                                                                              |
| -------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Access Lambda  | Same `zoa-lambda` image, `HANDLER_MODE=access`, **no VPC attachment**. Function URL with `AWS_IAM` auth (no API Gateway). Manages sessions, RunTask, discovery; DynamoDB on sessions + break-glass; laptop peer approve/reject when catalog requires it (`ZOA_APPROVAL_*` via `modules/zoa-access`). |
| Invoker role   | Central-account-trusted role; SREs assume via Central Account to call the Function URL.                                                                                                                                                                                                              |
| SSM parameters | **Central** (`aws.central_deployments` + replica): `/zoa/deployments/<deployment_name>` (Function URL + invoker). **RC**: reads/writes target rows under `TARGETS_SSM_PREFIX` (`/zoa/targets/<deployment>/…`) for `session start`.                                                                   |

The Access Lambda execution role (`aws_iam_role.access_lambda`) is **created** in `zoa-lambda` (RC instance) and **used** by `zoa-access` — this split keeps the trust relationship in the same apply graph as the boundary task definitions it needs to reference.

### RC/MC Config Wiring

- **RC** (`terraform/config/regional-cluster/`): `module.zoa` (data layer in the RC account) → `module.zoa_lambda` (RC VPC API/Worker + boundary + `access_lambda` role shell; RC target row in SSM when `targets_ssm_prefix` is set) → `module.zoa_access` (Access Lambda + invoker; depends on `zoa_lambda` for boundary ARNs). Pipeline `TF_VAR_zoa_approval_directory_*` feeds **both** `module.zoa_lambda` and `module.zoa_access` on RC. `management_clusters` (`id:account_id` list) becomes `mc_account_ids` on Access so the session plane can STS into MC **boundary exec-scoped** roles for `RunTask`. `module.zoa` exports table/bucket/KMS/ECR/**`zoa-data-access`** ARNs for MC.
- **MC** (`terraform/config/management-cluster/`): `module.zoa_lambda` only (API + Worker; no Access) — RC outputs and central approval-directory SSM via `provision-infra-mc.sh` (Dynamo/S3/KMS/**`zoa_data_access_role_arn`**, sessions table, ECR URL, **`zoa_access_lambda_role_arn`** for boundary task trust, **`TF_VAR_zoa_approval_directory_*`**, image tags from deploy config).
- **Cross-account data plane**: MC `*-zoa-lambda` roles assume RC **`zoa-data-access`** for DynamoDB and S3. Trust requires principals in the configured **MC OU** and an IAM role name suffix **`zoa-lambda`** (wildcard ARN condition), so only per-VPC ZOA Lambda roles qualify — not arbitrary principals in the OU.
- **SSM discovery (three namespaces)**:
  - **Central account** (providers `aws.central_deployments` + replica): `/zoa/deployments/<deployment_name>` — Access Function URL + invoker ARN (`module.zoa-access`).
  - **Central account** (pipeline read via `load_zoa_approval_directory_tf_vars_from_central` with SSM API region `us-east-1`, same as `zoa_central_deployments_primary_region` on RC Terraform): `/infra/zoa/approval-directory/*` — static team directory coordinates for peer approval (`bucket`, `key`, `region`, `root_approver_uids`). Written by **rosa-seaplane-internal** `control-account`; **all four parameters are required** on RC apply when `enable_regional_platform` is true and on MC apply when `enable_zoa` is true (`provision-infra-rc.sh` / `provision-infra-mc.sh`; missing SSM fails the pipeline before Terraform, same failure mode as missing `ou-path`). Terraform maps pipeline `TF_VAR_zoa_approval_directory_*` into Lambda env (below). No directory JSON or root UIDs in this repo.
  - **RC account**: `/zoa/targets/<deployment_name>/<cluster_id>` — boundary target JSON (API URL, ECS ARNs, subnets) for `zoa session start`. RC row: `module.zoa-lambda` on regional cluster. MC rows: combined `scripts/buildspec/provision-cluster.sh` → `scripts/buildspec/provision-mc-zoa-target-ssm.sh` → `terraform/config/mc-zoa-target-ssm-provisioning/` (separate `mc-zoa-target-ssm/<cluster_id>.tfstate` in the **RC account** via child admin role — same idea as kube-applier DynamoDB provisioning, **not** via `zoa-data-access`).

#### Approval directory → Lambda environment (Seaplane Terraform)

Central SSM values become module inputs `zoa_approval_directory_{bucket,key,region}` and `zoa_approval_root_approver_uids` (pipeline `TF_VAR_*`). Runtime names match [rosa-seaplane-zoa pkg/config](https://github.com/openshift-online/rosa-seaplane-zoa/blob/main/docs/platform/implementation.md#pkgconfig--environment-configuration) / approval workflow docs.

| Lambda personality | Terraform module             | `HANDLER_MODE` | Approval env vars (all four when enabled)                                                                                         |
| ------------------ | ---------------------------- | -------------- | --------------------------------------------------------------------------------------------------------------------------------- |
| **Access**         | `zoa-access` (RC only)       | `access`       | `ZOA_APPROVAL_DIRECTORY_BUCKET`, `ZOA_APPROVAL_DIRECTORY_KEY`, `ZOA_APPROVAL_DIRECTORY_REGION`, `ZOA_APPROVAL_ROOT_APPROVER_UIDS` |
| **API**            | `zoa-lambda` (API env merge) | `api`          | `ZOA_APPROVAL_DIRECTORY_BUCKET`, `ZOA_APPROVAL_DIRECTORY_KEY`, `ZOA_APPROVAL_DIRECTORY_REGION`, `ZOA_APPROVAL_ROOT_APPROVER_UIDS` |
| **Worker**         | `zoa-lambda` (`common_env`)  | `worker`       | _(none — peer approval is Access + API)_                                                                                          |

IAM `s3:GetObject` on the central `directory.json` object: **Access** role (`modules/zoa-access/approval-directory.tf` on `lambda_execution_role_name`); **VPC lambda** role (`modules/zoa-lambda/approval-directory.tf` on `aws_iam_role.lambda`, shared by API and Worker today — only API receives `ZOA_APPROVAL_*` env). MC stacks wire only **API + Worker** (`module.zoa_lambda`); Access runs on the RC regional stack.

### AWS cost allocation tags (ZOA)

All ZOA Terraform modules set **`Component=zoa`** and **`function=zoa`** on taggable resources (in addition to provider **`default_tags`**: `app-code`, `service-phase`, `cost-center`, `environment`). Modules: `zoa`, `zoa-lambda`, `zoa-access`. Central-account deployment SSM uses providers **`aws.central_deployments`** and **`aws.central_deployments_replica`** with the same org **`default_tags`**.

Access Lambda sets **`Component`** and **`function`** on boundary **ECS tasks** at `RunTask` (with session attribution tags). Activate these keys as cost allocation tags in AWS Billing for per-component reports.

## Configuration

Operational tuning (Lambda timeouts and reserved concurrency, session max duration / idle / stale-creating windows, boundary task size, DynamoDB TTL, FedRAMP log retention floors) is declared in `config/<environment>/defaults.yaml` (for example `zoa_boundary_session_idle_timeout_seconds`, `zoa_boundary_session_stale_creating_seconds`, `zoa_boundary_session_max_duration_hours`) and rendered into pipeline Terraform inputs. Terraform modules map those keys to **Lambda environment variables** and ECS task definitions — see [`terraform/modules/zoa-lambda/README.md`](../../terraform/modules/zoa-lambda/README.md), [`terraform/modules/zoa-access/README.md`](../../terraform/modules/zoa-access/README.md), and [`config/defaults.yaml`](../../config/defaults.yaml).

**Do not duplicate the full runtime env catalog here.** The authoritative list of `SESSION_*` and other process env vars (names, defaults, `HANDLER_MODE` scope) lives in the ZOA repository: [`docs/platform/implementation.md`](https://github.com/openshift-online/rosa-seaplane-zoa/blob/main/docs/platform/implementation.md#pkgconfig--environment-configuration) and [`docs/trusted-actions/timeout-tuning.md`](https://github.com/openshift-online/rosa-seaplane-zoa/blob/main/docs/trusted-actions/timeout-tuning.md#access-lambda-and-boundary-sessions). **Exception (Seaplane-owned wiring):** central approval directory coordinates → `ZOA_APPROVAL_*` on **Access** and **API** (not Worker) — [Approval directory → Lambda environment](#approval-directory--lambda-environment-seaplane-terraform) and module READMEs under `terraform/modules/zoa-lambda` / `terraform/modules/zoa-access`. Session reaper behavior: [`docs/boundary/session-reaper.md`](https://github.com/openshift-online/rosa-seaplane-zoa/blob/main/docs/boundary/session-reaper.md). Worker schedules (TA + break-glass + sessions): [`docs/platform/worker-routes.md`](https://github.com/openshift-online/rosa-seaplane-zoa/blob/main/docs/platform/worker-routes.md).

## Security Model

| Layer                  | Mechanism                                                                                                                                                                                                                                                                                      |
| ---------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| API authentication     | Function URL with `AWS_IAM` auth type — requires valid SigV4 signature from caller                                                                                                                                                                                                             |
| Caller identity        | Extracted from SigV4: Account ID, Caller ARN, operator name (from session name). Recorded on every execution.                                                                                                                                                                                  |
| Identity bridge        | Boundary callers: ECS task ARN → DynamoDB session lookup → human operator. TA and break-glass audit attribute the person, not the task role ([identity bridge](https://github.com/openshift-online/rosa-seaplane-zoa/blob/main/docs/platform/identity-bridge.md)).                             |
| Session isolation      | Access API binds sessions to the SigV4 operator; `session join` / `session terminate` are owner-only. ECS Exec uses credentials scoped to one task.                                                                                                                                            |
| Network isolation      | Lambda runs inside the target VPC (private subnets only). Boundary ECS in same VPC. No public endpoints.                                                                                                                                                                                       |
| Cross-account data     | MC `*-zoa-lambda` roles **STS AssumeRole** to RC `zoa-data-access` for DynamoDB and S3 (trust: MC OU path + `PrincipalArn` `*-zoa-lambda`). RC **S3 bucket policy** separately allows scoped cross-account `PutObject` from MC `*-zoa-job` and `zoa-aws-*` roles under the same OU conditions. |
| TA-scoped permissions  | Separate `zoa-aws-read` and `zoa-aws-write` IAM roles assumed per execution via STS session policy                                                                                                                                                                                             |
| K8s RBAC per execution | Per-execution ServiceAccount (`zoa-runner-<exec-id>`) with minimal Role from TA template                                                                                                                                                                                                       |
| Break-glass RBAC       | Per-grant kube objects `zoa-bg-<requestId>`; Worker GC after expiry. AWS scope uses standing break-glass IAM roles + STS session credentials (no per-request IAM entities).                                                                                                                    |
| Encryption at rest     | KMS for DynamoDB + S3 + CloudWatch Logs; SQS server-side encryption (SSE-SQS) for DLQ                                                                                                                                                                                                          |
| Session audit          | ECS Exec transcripts → CloudWatch `.../zoa-boundary/ssm-sessions` (KMS). Container stdout → `/ecs/<cluster>/zoa-boundary`.                                                                                                                                                                     |
| Session enforcement    | Worker reaper: deadline, stale `creating`, then idle. Deadlines set at session start, not modifiable from inside the container. Detail: [session reaper](https://github.com/openshift-online/rosa-seaplane-zoa/blob/main/docs/boundary/session-reaper.md).                                     |
| Audit trail            | Every API call → DynamoDB audit table. Every execution → DynamoDB executions table. Logs → CloudWatch (365d).                                                                                                                                                                                  |
| Reason enforcement     | Session start, every `zoa action run`, and every `zoa breakglass request` require a tagged reason (Jira/PD ticket format). Validated on Access (sessions) and API (TAs, break-glass).                                                                                                          |
| EKS circuit breaker    | Trips after 3 consecutive EKS API failures within 30s; fast-fails for 60s to prevent timeout exhaustion. See [`circuit_breaker.go`](https://github.com/openshift-online/rosa-seaplane-zoa/blob/main/pkg/executor/circuit_breaker.go).                                                          |

For contributor-oriented package layout and safety controls, see [platform implementation](https://github.com/openshift-online/rosa-seaplane-zoa/blob/main/docs/platform/implementation.md). Pillar execution and RBAC detail: [Trusted Actions execution](https://github.com/openshift-online/rosa-seaplane-zoa/blob/main/docs/trusted-actions/execution.md), [break-glass execution](https://github.com/openshift-online/rosa-seaplane-zoa/blob/main/docs/break-glass/execution.md).

## Deployment Flow

Konflux/Tekton builds three images (`zoa-lambda`, `zoa-runner`, `zoa-boundary`) and publishes them to Quay (or the configured CI registry). Terraform pins each workload by tag in environment config:

| Image          | Consumed by                     | How it reaches the cluster                                                                               |
| -------------- | ------------------------------- | -------------------------------------------------------------------------------------------------------- |
| `zoa-lambda`   | API, Worker, and Access Lambdas | Mirrored into RC **ECR** (`modules/zoa`, skopeo); Lambdas pull from ECR (MC Lambdas use the RC ECR URL). |
| `zoa-runner`   | Async TA K8s Jobs               | **Source registry** (`zoa_runner_source_image` + tag); EKS nodes pull directly — no RC ECR mirror.       |
| `zoa-boundary` | Boundary ECS Fargate tasks      | **Source registry** (`zoa_boundary_source_image` + tag); task definition references the full image ref.  |

```
Konflux/Tekton → Quay (3 images, :<commit-sha>)
     │
     ├── zoa-lambda  ──skopeo──► ECR (RC) ──► Lambda functions (RC + MC)
     ├── zoa-runner  ─────────► Job image URI in TF (nodes pull from Quay)
     └── zoa-boundary ────────► ECS task definition (Fargate pulls from Quay)
```

**Rollback**: Set `zoa_lambda_image_tag`, `zoa_runner_image_tag`, or `zoa_boundary_image_tag` to a previous commit SHA and `terraform apply`. Lambda picks up the new image on next cold start; ECS tasks use the new task definition on next `session start`. No draining, no rolling update.

## Observability

| Signal                   | Source               | Status    | How                                                                                          |
| ------------------------ | -------------------- | --------- | -------------------------------------------------------------------------------------------- |
| Invocation errors        | AWS/Lambda namespace | Available | YACE scrape → Prometheus/Thanos; Grafana **Lambda** + **ZOA** dashboards                     |
| Duration P50/P99         | AWS/Lambda namespace | Available | YACE `Duration` Average + p99                                                                |
| Throttles / concurrency  | AWS/Lambda namespace | Available | YACE `Throttles`, `ConcurrentExecutions`                                                     |
| DLQ depth                | AWS/SQS              | Available | YACE `ApproximateNumberOfMessagesVisible` on `*-zoa-dlq`; pages if > 0 for 5m                |
| Business metrics         | ZOA custom namespace | Available | EMF from Go (`ExecutionCount`, HTTP, rejections, reconciler/GC, circuit breaker)             |
| Execution outcomes       | DynamoDB             | Available | Queryable via `zoa action history` / `zoa action get` (forensics, not SLIs)                  |
| Logs                     | CloudWatch Logs      | Available | 365-day retention, JSON structured, filterable via CW Insights                               |
| CW Exporter → Prometheus | YACE on RC + MC      | Available | Discovery: `AWS/Lambda`, `AWS/SQS`; top-level `customNamespace` job for `ZOA`                |
| PrometheusRules alerting | Thanos Ruler (RC)    | Available | `alerting-rules/templates/zoa.yaml` — DLQ, worker errors, reconciler heartbeat, TA/API rates |

Two Grafana dashboards: **Lambda** (infrastructure) and **ZOA** (unified service view with SLO panels, activity breakdowns, per-TA drill-down, and worker pipeline health).

### Source of Truth

| What                         | Location                                                                                                                 |
| ---------------------------- | ------------------------------------------------------------------------------------------------------------------------ |
| Recording rules and alerts   | [`alerting-rules/templates/zoa.yaml`](../../argocd/config/regional-cluster/alerting-rules/templates/zoa.yaml)            |
| Dashboard                    | [`grafana/dashboards/zoa/zoa.json`](../../argocd/config/regional-cluster/grafana/dashboards/zoa/zoa.json)                |
| YACE scrape config (RC)      | [`cloudwatch-exporter/values.yaml` (RC)](../../argocd/config/regional-cluster/cloudwatch-exporter/values.yaml)           |
| YACE scrape config (MC)      | [`cloudwatch-exporter/values.yaml` (MC)](../../argocd/config/management-cluster/cloudwatch-exporter/values.yaml)         |
| EMF metrics catalog and logs | [ZOA observability docs](https://github.com/openshift-online/rosa-seaplane-zoa/blob/main/docs/platform/observability.md) |

## Cost

| Component              | Pricing model                                         | Estimate (per cluster, moderate use) |
| ---------------------- | ----------------------------------------------------- | ------------------------------------ |
| Lambda (API + Worker)  | Per-ms execution + per-request ($0.20/1M). Zero idle. | < $5/month                           |
| Lambda (Access, RC)    | Per-ms execution. Very low volume.                    | < $0.50/month                        |
| ECS Fargate (boundary) | Per-vCPU-hour + per-GB-hour. Zero idle (ephemeral).   | < $3/month (scales with session use) |
| DynamoDB (on-demand)   | $1.25/1M writes, $0.25/1M reads                       | < $2/month                           |
| S3 (artifacts)         | Standard + Intelligent-Tiering (30d) + expire (365d)  | < $1/month                           |
| EventBridge Scheduler  | Free tier covers all schedules                        | $0                                   |
| CloudWatch Logs        | $0.50/GB ingested                                     | < $3/month                           |
| ECR                    | $0.10/GB stored                                       | < $0.50/month                        |
| **Total per VPC**      |                                                       | **< $15/month**                      |

Graviton/arm64 migration planned for ~20% Lambda cost reduction.

## Further reading

Platform Terraform for ZOA lives under [`terraform/modules/zoa/`](../../terraform/modules/zoa/), [`terraform/modules/zoa-access/`](../../terraform/modules/zoa-access/), and [`terraform/modules/zoa-lambda/`](../../terraform/modules/zoa-lambda/), wired from [`terraform/config/regional-cluster/`](../../terraform/config/regional-cluster/) and [`terraform/config/management-cluster/`](../../terraform/config/management-cluster/).

Operator workflows, API details, TA development, boundary session logging, and observability are documented in the [rosa-seaplane-zoa documentation index](https://github.com/openshift-online/rosa-seaplane-zoa/blob/main/docs/README.md).
