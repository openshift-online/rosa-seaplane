# Shared storage validation for Seaplane

**Last Updated Date**: 2026-12-02

**Status**: Proposed

**Tracking**: [Epic](https://redhat.atlassian.net/browse/ROSAENG-67906) · [Design](https://redhat.atlassian.net/browse/ROSAENG-76410) · [Implementation](https://redhat.atlassian.net/browse/ROSAENG-76411)

## Summary

Go structs in Git define the storage JSON shape, and Seaplane storage markers define allowed values and changes. CD publishes versioned schemas in PostgreSQL. The API and operator validate writes in their shared `seaplane-db` Go library, and PostgreSQL guards each commit against stale schema and object revisions.

## Context

Operator writes bypass API handler checks. Neither the public request nor the rendered HyperShift resource describes what is valid in storage. For example, a stored NodePool can have an empty image and inherit its parent Cluster's image when rendered.

This design covers Cluster, NodePool, OidcConfig, DNSReservation, Placement, ManagementCluster, and Index in `seaplane.io/v1alpha1`, identified by group, version, and kind. Validation excludes only the saved rendered `hypershift.openshift.io/v1beta1` HostedCluster and NodePool. For every other type, a missing or invalid schema blocks the write. Normal writes go through `seaplane-db`. Direct administrator SQL bypasses Go validation.

## Build and release

```mermaid
flowchart LR
    G[Internal Go types + storage markers] --> B[CI: generate and test CRD]
    B --> P[CD: publish r2]
    P --> C{Compatible?}
    C -->|Yes| A[Activate r2]
    C -->|No| K[Keep r1 active]
```

**Author.** Put storage rules on Go types in `api/v1alpha1` with `+seaplane:storage:*` markers. `hack/api-codegen` scans those markers. Shape extraction includes nested passthrough fields and custom encodings. For example, `spec.maxSurge` can serialize as `2` or `"25%"`. The generator ignores `+kubebuilder:validation:*` and `+kubebuilder:default` markers from Seaplane and HyperShift types. Use OpenAPI for required fields, nullability, and limits. Use CEL for cross-field and transition checks. For nested `hypershiftv1beta1.*` fields, place parent CEL or path-targeted markers on the owning Seaplane type, such as `NodePoolSpec` or `ClusterSpec`, rather than on generated passthrough files or new mirror structs. Example `NodePoolSpec` markers:

```go
// +seaplane:storage:path=nodePool.platform.aws.rootVolume.size,anyOf="[{enum:[0]},{minimum:8}]"
// +seaplane:storage:cel:rule="!has(oldSelf.internalPoolId) || oldSelf.internalPoolId == '' || (has(self.internalPoolId) && self.internalPoolId == oldSelf.internalPoolId)"
type NodePoolSpec struct { ... }
```

**Build.** CI extracts shape-only OpenAPI schemas from Go types, attaches the storage markers, and emits a CRD document with `openAPIV3Schema`, not Go validators. At `size`, the output is an `int64` integer with the two alternatives above. The build fails on unknown paths, conflicting declarations, or invalid nested CEL, including message expressions. The generator collects all declared rules for a node; it never patches an array by index or overwrites another rule. Review existing kubebuilder constraints before copying, adapting, or retiring them. Do not auto-translate them at build time. Public schemas and envtest CRDs stay unchanged, and the build needs no Kubernetes API server.

**Publish, then activate.** Only the release pipeline may publish or activate schemas. Publishing inserts a new immutable CRD revision with a database-assigned ID and leaves the active pointer on the current revision. The ID identifies the published artifact in that database, not a hash of upstream source schemas. Log the resource type and revision on every validation failure.

Before activating a revision, CD tests existing records and the JSON each supported writer would save on spec and status updates. Typed Go round trips can turn absent fields into empty values. Migrate incompatible data and upgrade incompatible readers and writers first. When tightening a rule, quiesce writes for the final scan and activation so no incompatible row slips in. Apply the same gate on later releases and rollbacks. Bootstrap the schema registry before enabling writers, and reject any binary that bypasses the revision guard.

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
    L->>L: Check candidate JSON, CEL and owner fields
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
- **Update.** Validate the candidate JSON against raw stored JSON (`oldSelf`). A spec update keeps stored status and deletion time. A status update keeps stored spec and metadata. Preserve no-op suppression.
- **Ownership.** Check that namespace, account label, and stored account agree where applicable. Protect owner references and immutable ownership labels. NodePool and Placement parent references must match the Cluster UID label. DNS and OIDC claim labels stay mutable. Caller permissions, customer-editable fields, and parent access stay in the API.
- **Commit.** PostgreSQL holds a shared lock on the active-pointer row through commit so writes serialize with activation. Updates also require matching object UID and version. If `r2` activates after Go validated against `r1`, PostgreSQL rejects the write, and `seaplane-db` reloads `r2` and revalidates. On an object conflict, the caller rereads the row, rebuilds the update, and rechecks permissions. Failed writes do not advance the object version or notify watchers. PostgreSQL enforces these preconditions, not CEL.
- **Delete.** Mark the stored row, not the caller's copy. Allow a mark-only deletion update and removal of existing finalizers during deletion even when unrelated stored fields are invalid. Preserve all other stored JSON and require the same commit preconditions. This is not a general exemption for old records.

## Storage acceptance cases

These are implementation test requirements, not a production policy file. Test real serialized objects from both writers. Do not treat missing, null, `0`, `false`, and `""` as interchangeable.

| Case                                               | Accept                                                                                                                                                             | Reject                                                                     |
| -------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------ | -------------------------------------------------------------------------- |
| AWS NodePool root volume                           | `0` (default later), `8` GiB or more                                                                                                                               | Negative or `1` through `7`                                                |
| Cluster autoscaling with `scaleDown`               | Omitted `scaling` or explicit `ScaleUpAndScaleDown`. Preserve absence in storage; the downstream HostedCluster CRD defaults it on admission.                       | `ScaleUpOnly` with `scaleDown`                                             |
| NodePool replacement strategy with `rollingUpdate` | Missing `strategy`, `""`, or `RollingUpdate`. Guard presence before reading the value, and validate supplied rolling-update settings.                              | A different explicit strategy with `rollingUpdate`                         |
| NodePool upgrade mode                              | Empty means `Replace` at render time. Allow empty to stay empty or become explicit `Replace`. Keep an explicit mode fixed.                                         | Empty to `InPlace`, any change of effective mode, or unsupported values    |
| Release and networks                               | Empty Cluster or NodePool release image; missing Cluster networks or empty etcd mode before provisioning; null services when none supplied. Validate supplied values. | Changing or clearing bound networks or a populated etcd mode               |
| Stored bindings                                    | Account, parent, DNS reservation, and allocated hosted name can be filled when unbound. Cluster OIDC reference is fixed at creation.                               | Reassigning or clearing a binding; changing OIDC reference even from empty |

Cover set-once IDs, OIDC credential presence versus empty string, upgrade budgets across multiple fields, and cleanup-only updates. Prove that an old validator cannot commit after activation, including after a lost watch notification or reconnect. Also test a rule relaxation. If a stale cached validator rejects a newly valid status update, read the active revision and revalidate against the new schema before returning an error.

## Alternatives Considered

- API-only checks miss operator writes. Full validation in SQL would cover direct SQL callers, but Aurora PostgreSQL lacks native OpenAPI v3 and CEL engines. Reimplementing rules in PL/pgSQL would duplicate 7 type schemas and move validation CPU onto the database writer.
- Bundled schemas require an application rollout to change rules. A database watch alone still allows stale writes, so the transaction guard is required.
- Patching inherited validation arrays ties storage behavior to upstream rule order. Hand-authoring the full shape duplicates large nested Go types. Separate YAML rule files split shape from rules when `hack/api-codegen` already scans `+seaplane:*` markers. Auto-translating `+kubebuilder:*` markers at build time couples storage to public-API and HyperShift changes. Generated Go validation functions are unnecessary.

## Design Rationale

Keep shape and storage rules together on Go types while isolating storage from `+kubebuilder:*` and HyperShift markers. Reuse `hack/api-codegen` at build time and the Kubernetes schema and CEL libraries in Go at runtime without registering CRDs. Verify shape-only generation and storage markers on NodePool before extending to all types.

## Consequences

### Positive

Compatible rule changes need no application redeploy. API and operator writes must pass the active rules without forcing HyperShift defaults into storage.

### Negative

We must maintain the schema generator, release checks, and revision-aware write path. A stricter rule can block unrelated status updates. Measure schema fetches, status reads, compilation, validation latency, and activation-lock contention with representative objects before enabling enforcement.

## Cross-Cutting Concerns

Fail closed on unavailable schemas, invalid CEL, or exhausted evaluation budgets. Rebuild the operator cache at startup and refresh on reconnect; never skip validation because the watch is late. Bound CEL work, honor cancellation, and reject objects larger than 3 MiB. Report invalid fields without rejected values or secret-derived messages, and distinguish infrastructure errors from invalid input. Preserve API status codes: 422 for Cluster and NodePool, 400 for OIDC and DNS.

See the [regional architecture](regional-control-plane-architecture.md) and [database guidelines](https://github.com/openshift-online/rosa-seaplane-api/blob/main/docs/seaplane-db-guidelines.md). Update the database guidelines when enforcement ships.
