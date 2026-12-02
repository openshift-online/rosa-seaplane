# Shared storage validation for Seaplane

**Last Updated Date**: 2026-12-02

**Status**: Proposed

**Tracking**: [Epic](https://redhat.atlassian.net/browse/ROSAENG-67906) · [Design](https://redhat.atlassian.net/browse/ROSAENG-76410) · [Implementation](https://redhat.atlassian.net/browse/ROSAENG-76411)

## Summary

Generate the storage schema from two inputs in Git: internal Go types define the JSON shape; Seaplane-owned YAML defines allowed values and changes. Publish versioned schemas in PostgreSQL. The API and operator validate in their shared `seaplane-db` Go library; PostgreSQL guards the commit against stale schema and object revisions.

## Context

Operator writes bypass API handler checks. Neither the public request nor the complete rendered HyperShift resource describes exactly what is valid in storage. For example, a stored NodePool can have an empty image and inherit its parent Cluster’s image when rendered.

This covers Cluster, NodePool, OidcConfig, DNSReservation, Placement, ManagementCluster and Index in `seaplane.io/v1alpha1`. Identify types by group/version/kind. Exclude only the saved rendered `hypershift.openshift.io/v1beta1` HostedCluster and NodePool; otherwise a missing or invalid schema blocks the write. Normal writes use the library. Direct administrator SQL is a trusted bypass, not subject to Go validation.

## Build and release

```mermaid
flowchart LR
    G[Internal Go types] --> B[CI: generate and test CRD]
    Y[Seaplane YAML rules] --> B
    B --> P[CD: publish r2]
    P --> C{Compatible?}
    C -->|Yes| A[Activate r2]
    C -->|No| K[Keep r1 active]
```

**Author.** Use one rule file per group/version/kind, keyed by JSON field path. Generate wire types including nested passthrough fields and custom encodings: `spec.maxSurge` can serialize as `2` or `"25%"`. Do not import validation markers or defaults as storage policy. Express requiredness, nullability and limits in OpenAPI, cross-field and transition checks in CEL. Example NodePool input (excerpt):

```yaml
spec.nodePool.platform.aws.rootVolume.size:
  anyOf: [{ enum: [0] }, { minimum: 8 }]
spec:
  x-kubernetes-validations:
    - rule: >-
        !has(oldSelf.internalPoolId) || oldSelf.internalPoolId == '' ||
        (has(self.internalPoolId) && self.internalPoolId == oldSelf.internalPoolId)
```

**Build.** Attach rules to the generated shape. CI emits a CRD document with `openAPIV3Schema`, not Go validators. At `size` the result is an integer (`int64`) with the two alternatives above. Fail on unknown paths, conflicting declarations or invalid nested CEL (including message expressions). Collect all declared rules for a node; never patch an array by index or silently overwrite one rule with another. Review existing constraints before retaining, adapting or retiring them. Public schemas and envtest CRDs remain unchanged. No Kubernetes API server is needed.

**Publish, then activate.** Only the release process may publish or activate schemas. Publishing inserts a new immutable CRD revision with a database-assigned ID; it does not change the active pointer for that resource type. The ID identifies the exact published artifact in that database, not a hash of upstream source schemas. Log the type and revision used for each validation failure.

Before activation, test current records and the JSON **each supported writer would save** on spec and status updates. Typed round trips can change absent fields to empty values. Migrate incompatible data and upgrade incompatible readers/writers first. For a tightening, quiesce writes for the final scan and activation so the scan cannot miss a last incompatible row. Apply the same gate on subsequent releases and rollback. Bootstrap the registry before enabling writers; do not admit a binary that bypasses the revision guard.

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

- **Create:** validate the prepared internal object without defaulting, pruning or rounding integers. Size `7` fails; `0` is stored unchanged. The [NodePool renderer](https://github.com/openshift-online/rosa-seaplane-api/blob/4efc381d/seaplane-operator/internal/render/nodepool.go#L65-L100) supplies the image and root-volume defaults downstream.
- **Update:** validate the exact candidate against raw stored JSON (`oldSelf`). A spec update keeps stored status and deletion time; a status update keeps stored spec and metadata. Preserve no-op suppression.
- **Ownership:** separately check that namespace, account label and stored account agree where applicable; protect owner references and immutable ownership labels. NodePool and Placement parent references must agree with the Cluster UID label. DNS/OIDC claim labels remain mutable. Caller permissions, customer-editable fields and parent access stay in the API.
- **Commit:** serialize the active-revision check with activation, for example by holding a shared lock on the active-pointer row through commit. For updates also require matching object UID and version. If `r2` activates after validation under `r1`, reject, reload and revalidate. On an object conflict, reread, rebuild and recheck permissions. Failed writes neither advance the object version nor notify watchers. PostgreSQL enforces these preconditions, not CEL.
- **Delete:** mark the stored row, not the caller’s copy. During deletion allow removal of existing finalizers despite unrelated unchanged invalid fields. Preserve all other stored JSON and require the same commit preconditions; this is not a general exemption for old records.

## Storage acceptance cases

These are implementation test requirements, not a production policy file. Check real serialized objects from both writers; do not treat missing, null, `0`, `false` and `""` as interchangeable.

| Case                                               | Accept                                                                                                                                                             | Reject                                                                     |
| -------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------ | -------------------------------------------------------------------------- |
| AWS NodePool root volume                           | `0` (default later), `8` GiB or more                                                                                                                               | Negative or `1` through `7`                                                |
| Cluster autoscaling with `scaleDown`               | Omitted `scaling` or explicit `ScaleUpAndScaleDown`. When omitted, preserve absence in storage; the downstream HostedCluster CRD defaults it on admission.         | `ScaleUpOnly` with `scaleDown`                                             |
| NodePool replacement strategy with `rollingUpdate` | Missing `strategy`, `""` or `RollingUpdate`; guard presence before reading the value. Check supplied rolling-update settings.                                      | A different explicit strategy with `rollingUpdate`                         |
| NodePool upgrade mode                              | Empty means `Replace` at render time. Permit empty to remain empty or become explicit `Replace`. Keep an explicit mode fixed.                                      | Empty to `InPlace`, any change of effective mode, or unsupported values    |
| Release and networks                               | Empty Cluster/NodePool release image; missing Cluster networks or empty etcd mode before provisioning; null services when none supplied. Validate supplied values. | Changing or clearing bound networks or a populated etcd mode               |
| Stored bindings                                    | Account, parent, DNS reservation and allocated hosted name can be filled when unbound. Cluster OIDC reference is fixed at creation.                                | Reassigning or clearing a binding; changing OIDC reference even from empty |

Cover set-once IDs, OIDC credential presence versus empty string, upgrade budgets across multiple fields, and cleanup-only updates. Prove that an old validator cannot commit after activation, including after a lost watch notification or reconnect. Also test a relaxation: if a stale cached validator rejects a newly valid status update, check the active revision and revalidate against the new schema instead of returning the stale error.

## Alternatives Considered

- API-only checks miss operator writes. Running full validation in SQL would cover direct SQL callers but require a PostgreSQL-compatible schema/CEL implementation.
- Bundled schemas require application rollout to change rules. A database watch alone still allows stale writes; the transaction guard is essential.
- Patching inherited validation arrays ties storage behavior to upstream rule order. Hand-authoring the full shape duplicates large nested Go types. New Go markers or generated validation functions are unnecessary for this design.

## Design Rationale

Keep the serialized shape aligned with the internal types while letting Seaplane own deferred fields and update semantics. Reuse the Kubernetes schema/CEL libraries in Go without registering the CRDs. Verify shape-only generation on NodePool before extending it to all types; the current envtest generator is not a storage-schema generator.

## Consequences

### Positive

Compatible rule changes need no application redeploy. API and operator writes must pass the active rules without forcing HyperShift defaults into storage.

### Negative

We must maintain the schema generator, release checks and revision-aware write path. A stricter rule can block otherwise unrelated status updates. Measure schema fetches, status reads, compilation, validation latency and activation-lock contention with representative objects before enabling enforcement.

## Cross-Cutting Concerns

Fail closed on unavailable schemas, invalid CEL or exhausted evaluation budgets. Rebuild the operator cache at startup and refresh on reconnect; never skip validation because the watch is late. Bound CEL work, honor cancellation and reject objects larger than 3 MiB. Report invalid fields without rejected values or secret-derived messages; distinguish infrastructure errors from invalid input. Preserve API validation responses (422 for Cluster/NodePool, 400 for OIDC/DNS).

See the [regional architecture](regional-control-plane-architecture.md) and [database guidelines](https://github.com/openshift-online/rosa-seaplane-api/blob/main/docs/seaplane-db-guidelines.md). Update the latter when enforcement ships.
