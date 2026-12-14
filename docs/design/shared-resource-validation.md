# Shared resource validation for Seaplane

**Last Updated Date**: 2026-12-14

**Status**: Proposed

**Tracking**: [Epic](https://redhat.atlassian.net/browse/ROSAENG-67906) · [Design](https://redhat.atlassian.net/browse/ROSAENG-76410) · [Implementation](https://redhat.atlassian.net/browse/ROSAENG-76411)

## Summary

Generate validation CRDs from `api/v1alpha1` Go types with their kubebuilder and upstream HyperShift markers intact, and record only the targeted overrides where mid-lifecycle objects diverge from upstream. Publish versioned CRDs in PostgreSQL. The API and operator validate whole objects in their shared `seaplane-db` Go library, and PostgreSQL guards each commit against stale schema and object revisions.

## Context

Operator writes bypass API handler checks. Neither the public request nor the rendered HyperShift resource describes every valid mid-lifecycle state. For example, a NodePool can have an empty release image and inherit its parent Cluster's image when rendered, or `rootVolume.size: 0` before the renderer applies the default.

Today `make manifests` runs `controller-gen` and then strips every `x-kubernetes-validations` block inside the HyperShift passthrough subtrees (195 blocks on Cluster, 35 on NodePool) so `envtest` accepts mid-lifecycle objects. Recording only the targeted mid-lifecycle overrides lets us keep upstream OpenAPI and CEL validation by default and remove the blanket CEL strip so `envtest` and `seaplane-db` enforce the same schema.

This design covers all `seaplane.io/v1alpha1` resource types, identified by group, version, and kind. Validation excludes only the saved rendered `hypershift.openshift.io/v1beta1` HostedCluster and NodePool. For every other type, a missing or invalid schema blocks the write once a schema is active. Normal writes go through `seaplane-db`. Direct administrator SQL bypasses Go validation.

## Build and release

```mermaid
flowchart LR
    G[Internal Go types + kubebuilder markers] --> B[CI: controller-gen + validation overrides]
    O[Mid-lifecycle validation overrides] --> B
    B --> P[CD: publish r2 if changed]
    P --> C{Compatible?}
    C -->|Yes| A[Activate r2 atomically]
    C -->|No| K[Keep r1 active]
```

**Author.** Keep existing `+kubebuilder:*` and upstream HyperShift markers as the validation baseline so forgetting a field inherits upstream rules instead of leaving it unvalidated. Record only the explicit mid-lifecycle relaxations and non-public field rules as `validationOverride` entries keyed by dotted JSON field path in `hack/api-codegen` (alongside the existing field registry). `writeMode` and `validationOverride` remain separate concerns: `writeMode` controls what customers may send, while `validationOverride` describes what is valid mid-lifecycle before the operator fills it in. Example overrides:

```json
{
  "fieldPath": "spec.nodePool.platform.aws.rootVolume.size",
  "validationOverride": { "anyOf": [{ "enum": [0] }, { "minimum": 8 }] }
}
```

```json
{
  "fieldPath": "spec.hostedCluster.release.image",
  "validationOverride": { "minLength": 0 }
}
```

For the first pass, defer cross-field rules already enforced in API Go (such as `<cluster>.<name>` naming), set-once binding rules (such as fixed OIDC references and immutable bindings), and ownership consistency checks (`seaplane.io/cluster-uid` agreeing with parent `ownerReferences`). Validate the whole object (spec, status, and metadata together) in `seaplane-db` from day one so adding cross-field, set-once, and ownership rules later requires no write-path rework.

**Build.** `make manifests` runs `controller-gen` on `api/v1alpha1` and applies the declared `validationOverride` entries instead of running `--strip-passthrough-cel`. Overrides also bound unbounded arrays (`spec.hostedCluster.services` and `spec.nodePool.taints`) so upstream CEL rules stay within Kubernetes static cost budgets. The build fails on unknown paths, accumulated `controller-tools` errors, or invalid OpenAPI/CEL (verified via `k8s.io/apiextensions-apiserver` static CRD validation). `envtest` and `seaplane-db` consume the same generated CRD manifests in `seaplane-operator/config/crd/bases/`. Public REST schemas stay unchanged, and the build needs no Kubernetes API server.

**Publish, then activate.** Only the release pipeline may publish or activate schemas. Compare each candidate CRD's canonical content hash against the active revision and skip unchanged GVKs so deploys do not create duplicate revisions or trigger unnecessary scans and recompiles. Publishing inserts a new immutable CRD revision with a database-assigned ID and leaves the active pointer on the current revision. Log the resource type and revision on every validation failure.

Before activating, CD validates existing records and the JSON each supported typed writer (`api/v1alpha1`) would save on spec and status updates. Run the full-table scan in a read-only transaction first (recording the max `txid_stamp`), then acquire the per-GVK exclusive advisory lock with a bounded `lock_timeout` and re-check only rows modified after that watermark. Activate all changed GVKs for a release in one atomic transaction so a compatibility failure on one type leaves all types on their previous active revisions. Apply the same gate on later releases and rollbacks. Upgrade incompatible writers before activating tighter rules, and bootstrap the schema registry before enabling fail-closed writers.

## Validate and commit

```mermaid
sequenceDiagram
    participant L as seaplane-db inside each writer
    participant P as PostgreSQL
    alt Platform API
        L->>P: Fetch active schema before write
        P-->>L: Schema and revision
    else Operator
        Note over L: Watch active revisions; cache compiled validator by type and revision
    end
    L->>L: Check candidate JSON and CEL
    opt Cached schema rejects candidate
        L->>P: Read active revision
        Note over L: If changed, reload and revalidate before reporting an error
    end
    opt Valid candidate
        L->>P: pgctl_write with checked revision and object preconditions
        P-->>L: Commit or conflict
    end
```

- **Create.** Validate the prepared internal object without defaulting, pruning, or rounding integers. Size `7` fails, and `0` stays `0` in storage. The [NodePool renderer](https://github.com/openshift-online/rosa-seaplane-api/blob/4efc381d/seaplane-operator/internal/render/nodepool.go#L65-L100) supplies the image and root-volume defaults downstream.
- **Update.** Check object UID and `resourceVersion` preconditions first so stale snapshots return 409 Conflict before running CEL against a newer stored row. Validate the whole candidate JSON against raw stored JSON (`oldSelf`). A spec update keeps stored status and deletion time. A status update keeps stored spec and metadata. Preserve no-op suppression.
- **Commit.** `pgctl_write` acquires a fair-queued shared transaction advisory lock (`pg_advisory_xact_lock_shared`) per GVK so concurrent writes never starve an activation waiting on the exclusive advisory lock. Once an active schema exists for a GVK, `pgctl_write` rejects missing (`NULL`) or mismatched schema revisions (`P0005`), preventing misconfigured binaries from bypassing validation. If `r2` activates after Go validated against `r1`, PostgreSQL rejects the write, and `seaplane-db` reloads `r2` and revalidates. Failed writes do not advance the object version or notify watchers. PostgreSQL enforces these preconditions, not CEL.
- **Delete.** Mark the stored row, not the caller's copy. Allow a mark-only deletion update and removal of existing finalizers during deletion even when unrelated stored fields are invalid. Compare untouched spec and metadata using exact JSON number equality. Preserve all other stored JSON and require the same commit preconditions. This is not a general exemption for old records.

## Acceptance cases (v1)

These are implementation test requirements for the first pass. Test real serialized objects from both writers. Do not treat missing, null, `0`, `false`, and `""` as interchangeable.

| Case                                               | Accept                                                                                                                                                                | Reject                                                                 |
| -------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------- |
| AWS NodePool root volume                           | `0` (default later), `8` GiB or more                                                                                                                                  | Negative or `1` through `7`                                            |
| Cluster autoscaling with `scaleDown`               | Omitted `scaling` or explicit `ScaleUpAndScaleDown`. Preserve absence in storage; the downstream HostedCluster CRD defaults it on admission.                          | `ScaleUpOnly` with `scaleDown`                                         |
| NodePool replacement strategy with `rollingUpdate` | Missing `strategy`, `""`, or `RollingUpdate`. Guard presence before reading the value, and validate supplied rolling-update settings.                                 | A different explicit strategy with `rollingUpdate`                     |
| NodePool upgrade mode                              | Empty means `Replace` at render time. Allow empty, `Replace`, or `InPlace` (deferred transition lock in follow-up).                                                   | Unsupported values                                                     |
| Release and networks                               | Empty Cluster or NodePool release image; missing Cluster networks or empty etcd mode before provisioning; null services when none supplied. Validate supplied values. | Invalid supplied network CIDRs, services, or etcd configurations       |
| Inherited upstream rules                           | Valid Cluster and NodePool fields satisfying kubebuilder and HyperShift OpenAPI and CEL constraints                                                                   | Upstream-invalid values (such as invalid taints, bad CIDRs, bad enums) |

Prove that an old validator cannot commit after activation, including after a lost watch notification or reconnect, and that a writer omitting the schema revision is rejected once a schema is active. Also test a rule relaxation: if a stale cached validator rejects a newly valid status update, read the active revision and revalidate against the new schema before returning an error.

Deferred to follow-up: cross-field rules already enforced in API Go, set-once binding transitions (account, parent, DNS reservation, allocated hosted name, fixed OIDC reference), and ownership consistency checks (`seaplane.io/cluster-uid` vs `ownerReferences`).

## Alternatives Considered

- API-only checks miss operator writes. Full validation in SQL would cover direct SQL callers, but Aurora PostgreSQL lacks native OpenAPI v3 and CEL engines. Reimplementing rules in PL/pgSQL would duplicate schemas and move validation CPU onto the database writer.
- Bundled schemas require an application rollout to change rules. A database watch alone still allows stale writes, so the transaction guard is required.
- Shape-only extraction with a new `+seaplane:storage:*` marker namespace adds another codegen pipeline and drops 195 Cluster and 35 NodePool upstream CEL rules by default unless restated by hand. Keeping kubebuilder markers as the baseline and overriding only mid-lifecycle divergences keeps upstream protection on every field and removes the passthrough CEL strip.
- Row-level `FOR SHARE`/`FOR UPDATE` locking on `storage_schema_active` can starve activation under continuous writes in PostgreSQL. Fair-queued transaction advisory locks prevent starvation.

## Design Rationale

Reuse `controller-gen`, existing kubebuilder and HyperShift markers, and `hack/api-codegen` so forgotten fields stay protected by upstream rules and `envtest` validates the same CRD that `seaplane-db` enforces. Reuse the Kubernetes schema and CEL libraries in Go at runtime without registering CRDs. Keep the write path validating whole objects so deferred cross-field, set-once, and ownership rules drop in cleanly later.

## Consequences

### Positive

Compatible rule changes need no application redeploy. API, operator, and `envtest` all validate against the same CRD without forcing HyperShift defaults into stored rows.

### Negative

We must maintain the mid-lifecycle override list, release compatibility checks, and revision-aware write path. Upstream HyperShift upgrades can tighten rules on inherited fields; the pre-activation compatibility scan catches incompatible rows before activation. Measure schema fetches, status reads, compilation, validation latency, and activation-lock contention with representative objects before enabling enforcement.

## Cross-Cutting Concerns

Fail closed on unavailable schemas, invalid CEL, or exhausted evaluation budgets. Rebuild the operator cache at startup, refresh on reconnect, and evict superseded revisions from the compiled validator cache. Bound CEL work, honor cancellation, and reject objects larger than 3 MiB. Report invalid fields without rejected values or secret-derived messages, and distinguish infrastructure errors from invalid input. Preserve API status codes: 422 for Cluster and NodePool, 400 for OIDC and DNS.

See the [regional architecture](regional-control-plane-architecture.md) and [database guidelines](https://github.com/openshift-online/rosa-seaplane-api/blob/main/docs/seaplane-db-guidelines.md). Update the database guidelines when enforcement ships.
