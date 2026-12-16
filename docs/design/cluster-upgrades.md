# ROSA V2 Cluster Upgrades

**Last Updated Date**: 2026-12-12

## Summary

ROSA V2 keeps every cluster in a region continuously upgraded to a per-channel "Default Z." The Default Z is chosen from the releases Cincinnati lists, using a Z-offset for maturity and a day-offset for progressive delivery. Releases that are excluded in Cincinnati or lack passing CI are skipped. Safety comes from CI coverage sourced from the live fleet's actual active z-release spread, rather than from per-cluster CVO risk evaluation or live Cincinnati graph-edge checks.

## Context

- **Problem Statement:** The fleet needs an automatic, low-touch way to keep a large, regionally-distributed set of clusters on safe, continuously-updated OCP Z/Y releases, catch regressions quickly, and give SRE controlled escape hatches, without centralized coordination across regions or per-cluster CVO-reported risk evaluation.
- **Constraints:** This design is bounded by OCP's current delivery model — OCP ships as a single monolithic release payload, so the platform cannot patch individual components; every fix (CVE, bug, or platform issue) arrives only as a whole Z-release and only after OCP's full release cycle completes. The machinery here is therefore built around whole-payload Z/Y transitions, not component-level patching. Beyond that: each region's Channel and Upgrade controllers (introduced in this document) operate independently (Regional Independence); the platform does not evaluate CVO-reported per-cluster risk; rollout must be progressive and staggered, not instantaneous; SRE overrides must go through ZOA TAs (Zero-operator-access Trusted Actions), not direct cluster access; EOL migration must reuse the same machinery as ordinary upgrades rather than a separate path.
- **Assumptions:** OCP's own nightly/candidate/stable release pipeline is a trustworthy signal that a Z-release has been vetted; platform-specific risk exclusions can already be declared today as regex-matched `from` entries in Cincinnati's `blocked-edges` graph-data, and the [Targeted Update Edge Blocking](https://github.com/openshift/enhancements/blob/master/enhancements/update/targeted-update-edge-blocking.md#fleet) enhancement's `Fleet`-scoped `matchingRules` (targeted OCP Q1 2027) will let those exclusions be scoped to the ROSA-HCP fleet specifically, instead of blocking every cluster on the affected version.

## Alternatives Considered

1. **Use CVO for per-cluster edge checking:** evaluate each cluster's own CVO-reported risks and graph edges before every upgrade decision. Rejected per the rationale in the [Alternative Spec for Managed Fleet z-stream selection](https://docs.google.com/document/d/1wYr-MW_r0i_tftD9rNM0HIfuU_BcbqUghdZno6F5yYM/edit?tab=t.0) document.
2. **Let customers select which Z to run:** expose Z-level choice directly to customers, not just channel/Y-level choice. Rejected because it fragments the fleet's active-version spread too much for CI to cover: Testing Requirements' live-fleet-sourced coverage model depends on the active spread staying narrow enough to fully test.
3. **Let customers opt into early Z-upgrades:** give customers a lever to adopt a new Z ahead of their channel's normal day-offset. Rejected as unnecessary: the design already keeps the whole fleet upgraded to Default Z almost continuously, so there's no meaningful "early" case left to expose.

## Design Rationale

- **Justification:** Deriving CI coverage from the live fleet (rather than live Cincinnati graph-edge checks or per-cluster CVO risk evaluation) means every version a customer could actually be on has already been proven to cross into the next target before that target is ever reached, with no runtime dependency on an external graph API.
- **Evidence:** Querying Cincinnati's real graph data showed that cross-minor edges are anchored to whatever X.Y+1.Z was latest at the time X.Y.Z was promoted — matching OCP's own process of testing upgradability "from X.Y.Z to the latest X.Y+1.Z" at promotion time; not to whatever our channel's Z-offset and day-offset currently resolve as Default Z. A literal edge-check against Default Z would therefore be brittle; the live-fleet-sourced model avoids that dependency entirely.
- **Comparison:** CVO-based per-cluster edge checking (alternative 1) would require the per-cluster risk evaluation this design explicitly avoids, for the reasons in the linked design notes. Customer-selectable Z (alternative 2) and early-upgrade opt-in (alternative 3) would both work against the fleet-wide CI coverage model this design depends on, for no corresponding benefit once the whole fleet is kept close to Default Z continuously.

## Consequences

### Positive

- No per-cluster CVO risk evaluation is needed; safety comes from CI coverage sourced from the live fleet instead.
- The fleet stays close to Default Z almost continuously, so there's little practical "drift" for the design to account for.
- SRE retains fine-grained override (pin, rollback, channel override, fleet-wide exclusion) entirely through ZOA Trusted Actions, with no direct cluster access.
- EOL migration reuses the same channel-targeting machinery as ordinary upgrades, including the EUS multi-minor hop, rather than a separate forced-upgrade path (see End of life).

### Negative

- The SLO breach alert's sensitivity decays over a version's lifetime as successful upgrades accumulate (see Risks); mitigated by bounding the ratio to a trailing window instead of each version's lifetime, not yet implemented.
- Pinning a cluster is not free: every distinct pinned version is a standing entry in the CI test matrix for as long as the pin exists (see Testing Requirements).
- Platform-specific risk exclusions are version-scoped, not fleet-scoped: an SRE-written Cincinnati `blocked-edges` entry (regex on `from`), prompted by the SLO breach alert, blocks the Z for every cluster on that version, not just ROSA-HCP. Automating that write to remove the manual SRE step is a separate seaplane-side target end state; narrowing the block to just the ROSA-HCP fleet awaits the `Fleet` condition type from the [Targeted Update Edge Blocking](https://github.com/openshift/enhancements/blob/master/enhancements/update/targeted-update-edge-blocking.md#fleet) enhancement, targeted for OCP Q1 2027.

## Cross-Cutting Concerns

### Reliability:

- **Observability:** see Monitoring & Observability Requirements.
- **Resiliency:** see the SLO breach alert in Progressive Rollout, and the Risks table for known gaps.

### Security:

- All per-cluster and Cincinnati-graph SRE overrides (pin, rollback, channel override, fleet-wide exclusion) go through ZOA Trusted Actions. A separate, higher-approval TA for rollback is not implemented yet; for now, rollback relies on SRE pinning an older Z by hand through the ordinary pin TA (see SRE Controls).
- The one exception is the `minVersion` hotfix floor (see Hotfixes), delivered through reviewed GitOps rather than a self-service ZOA TA: a floor that moves every cluster on a channel is a deliberate, auditable change that warrants PR review.

## Resources

- [OCP Upgrade Graph](https://access.redhat.com/labs/ocpupgradegraph/update_path)
- [OCP Release Status](https://amd64.ocp.releases.ci.openshift.org/)
- [Alternative Spec for Managed Fleet z-stream selection](https://docs.google.com/document/d/1wYr-MW_r0i_tftD9rNM0HIfuU_BcbqUghdZno6F5yYM/edit?tab=t.0)
- [Cluster upgrade rules and examples](cluster-upgrades-examples.md): precise rules for the Default Z and the per-cluster upgrade lifecycle, with worked examples.

## Terminology

- **Channel:** The rollout stream that declares the minor version and stability tier (e.g., stable-4.22, fast-4.23).
- **Default Z (x.y.default-z):** The target z-stream for a given channel in a region, i.e. the region's Channel CR `.status.default`.
- **In flight:** A cluster whose current upgrade has not yet soaked. It holds one of the region's `MAX_CONCURRENT_UPGRADES` slots.
- **Limited Support (LS):** A support state a cluster can enter (for example when it needs customer action or runs in a configuration with reduced support guarantees). LS clusters are not exempt from automatic upgrades (see Automatic Z-upgrades).
- **Pin:** The `seaplane.io/pin-version` label on a Cluster, set by SRE through a ZOA TA. It replaces the Default Z as the cluster's target (see SRE Controls).
- **Platform-specific risk exclusions:** Excluding a version through Cincinnati graph data: a platform-specific risk on the version, an exclusion interval containing it, or a `blocked-edges` entry targeting it (e.g., "don't upgrade ROSA V2 to 4.22.17"). Any such entry excludes the version from the Default Z, whatever its `from` pattern. Exclusions are written by SRE, prompted by the SLO breach alert (see Progressive Rollout), with pinned versions as a manual SRE escape hatch. This mechanism is available today, but blocks the version for every consumer of the graph, not just ROSA-HCP; the [Targeted Update Edge Blocking](https://github.com/openshift/enhancements/blob/master/enhancements/update/targeted-update-edge-blocking.md#fleet) enhancement's `Fleet`-scoped condition type (targeted OCP Q1 2027) will let exclusions be scoped to the ROSA-HCP fleet specifically.
- **Soaked:** An upgrade is soaked once the cluster has been healthy on the new release continuously for `minReadyDuration`.

## Design Principles

The platform will test upgrades from any active Z to any other Z within the same minor version. Safety comes from testing, not graph edges (no edge checking for z-stream jumps).

The goal is to stay close to current rather than waiting for long bake times, because extended delays (6-8 weeks) accumulate open CVEs. Safety comes from defense in depth via testing and progressive rollout, not from predicting all risks ahead of time.

The platform does **not** perform per-cluster CVO risk evaluation for Z-stream upgrades. CVO-reported cluster-specific risks are not factored into the automatic upgrade decision. Instead, the platform:

- Relies on CI testing to catch issues before rollout.
- Provides exclusions and pinned versions as an escape hatch for known exceptions.
- Will rely on the Cincinnati graph for platform-specific risk information (attached to z-releases).

### Default Z

The Default Z for a channel is governed by two independent offsets:

- **Z-offset (stability tier):** how many patch numbers back from the newest release listed in the channel the Default Z sits, whatever that newest release's state (excluded, failed CI, or too new for the region). It measures maturity: a release has matured once newer releases exist, because the broad OCP fleet has been running it. The offset is a control the platform owns and tunes per channel: a larger offset buys more soak time at the cost of carrying known CVEs and bug fixes longer, a smaller one trades soak time for fresher fixes, and we set each channel's value wherever that trade-off balances best, revising it as real-world data warrants. The values used in this document (stable/eus at 1, latest minus one; fast at 0, the newest listed Z) are starting points.
- **Day-offset (progressive delivery):** how many days a Z must have been listed in the channel before a region adopts it as Default Z, so a new Z doesn't land on every region at once (see Cross-Region Promotion). This is a per-region setting, unrelated to channel stability tier.

The Default Z is the newest release at or below the Z-offset's landing point that has passed ROSA V2 CI, is not excluded in Cincinnati, and has been listed for the day-offset; it never moves above the landing point. A `minVersion` hotfix floor can override both offsets (see Hotfixes). When no release qualifies, the channel has no Default Z: it is removed from the channels customers can select, and SRE is paged if the channel is public and clusters use it. [Rules D1–D9](cluster-upgrades-examples.md#part-1-channels-and-default-z) define every case.

For example, with Z-offset 1 and day-offset 0:

<!-- prettier-ignore -->
| Releases listed in stable-4.20 | Default Z | Why |
| --- | --- | --- |
| 4.20.13, 4.20.14, 4.20.15 | 4.20.14 | Newest minus one |
| 4.20.13, 4.20.14, 4.20.15 *(excluded)* | 4.20.14 | The offset still counts from 4.20.15; 4.20.14 has matured |
| 4.20.13, 4.20.14 *(excluded)*, 4.20.15 | 4.20.13 | The offset lands on excluded 4.20.14, so it walks back, never forward |

Nightly and candidate channels follow the same rules, but their releases share patch numbers. So their releases are ordered by version: nightlies by build time, candidates as ec, then rc, then GA. Their Z-offset counts releases. With a Z-offset of 0, the Default Z is the newest release that has passed ROSA V2 CI.

### Channels

The supported channels are the channels Cincinnati lists that match a GitOps allowlist. Nightly channels come from Sippy instead, which lists only the nightlies OCP has accepted.

- Each allowlist entry is a regular expression, matched against the whole channel name.
- An entry carries the settings for the channels it matches: feature gates, Z-offset, `minVersion`, required acknowledgments and EOL dates.
- A channel takes its settings from the first entry that matches it.

Some channels might only be accessible under feature gates.

Each region keeps its own Channel CR for every supported channel, holding that region's Default Z, so the same channel can have different Default Zs in different regions. A Channel CR is never deleted. If Cincinnati (or Sippy) stops listing the channel, or no allowlist entry matches it any more, the CR records that in one of two separate conditions, and the channel becomes disabled. A disabled channel has no Default Z and isn't selectable; clusters already on it stay, and SRE is paged if clusters use it. The channel becomes enabled again when both conditions clear. [Rules G1–G4](cluster-upgrades-examples.md#channel-discovery) define every case.

## Installation

Every install names a channel (e.g., stable-4.21), chosen from the channels the customer can select, which the API lists. The channel must be enabled, its feature gates must be satisfied, its installs must not have closed, and it must have a Default Z. The platform installs that Default Z.

Feature-gated controls exist for internal, non-production use only, and are never reachable by external customers. Each control is an API field with its own feature gate, granted per AWS account:

- a `spec.release.image` override at install, which is an unvalidated pass-through to OCP
- access to private channels, such as nightly and candidate channels
- setting and changing `pin-version`, at install and afterwards. This lets internal users install an exact payload, including an untested one, and move to another by changing the pin. CI relies on it (see Testing Requirements).
- disabling automatic upgrades, at install and afterwards. The controller then never moves the cluster to a new Default Z, but a pin change still upgrades it.

Customer clusters have none of these gates: their pins are set only by SRE, through a ZOA TA (see SRE Controls).

A channel is required even when one of these controls supplies the release. A request that gives both a raw image and a pin is refused. [Rules N1–N4](cluster-upgrades-examples.md#part-3-installs-channel-changes-and-end-of-life) define every case.

## Automatic Z-upgrades

The platform keeps the fleet continuously upgraded to the Default Z of each cluster's channel. The Default Z never moves a cluster to an older release. If an exclusion drops the Default Z below a cluster's release, the cluster stays where it is until the Default Z passes it or SRE pins it.

Limited Support clusters are not exempt from this. Keeping them on the Default Z like every other cluster is what keeps them inside the active-version spread CI covers (see Testing Requirements); holding one back on an old Z would both widen the CI matrix and leave it unpatched. If a specific Limited Support cluster genuinely must hold a version, that is handled through the ordinary per-cluster pin (see SRE Controls), not a blanket Limited Support exemption.

Health is a separate question from support status. An automatic upgrade starts only if the cluster is healthy on the release it runs, because upgrading a broken cluster rarely fixes it and hides the original fault. A pin-driven upgrade has no health requirement, because rollbacks and fixes often target unhealthy clusters. An unhealthy cluster usually pages SRE through its own health alerts. Separately, SRE is warned when health has kept a cluster from upgrading for longer than `unhealthyUpgradeWarnAfter`, since the cluster is falling behind the spread CI covers.

### Progressive Rollout

Progressive rollout is per-region: each region drives its own clusters to the Default Z independently, with no central orchestration. The platform upgrades continuously, capped by `MAX_CONCURRENT_UPGRADES` (the number of in-flight upgrades across the region). A slot is held from the moment a cluster is targeted until the upgrade soaks, an SRE pin replaces it, or the cluster's deletion is requested. No timeout frees a slot, so a broken Z that leaves clusters stuck naturally wedges the rollout instead of pouring more clusters into it. When more clusters are waiting than there are free slots, pinned clusters go first, then clusters partway through an EUS multi-minor hop, then everyone else. Within each group, the cluster that has waited longest goes first, and ties go to the lower cluster ID.

An upgrade soaks once the cluster has been healthy on the new release continuously for `minReadyDuration`; if it loses health, the clock restarts when health returns. Neither a new Default Z nor a Cincinnati exclusion moves an in-flight cluster to a different target; only an SRE pin does. [Rules L1–L10](cluster-upgrades-examples.md#part-2-upgrade-lifecycle) define the lifecycle, its conditions and its metrics.

The controller collects upgrade outcomes and uses them as its own feedback signal. A cluster is _stuck_ if it isn't healthy on the new release within `upgradeSuccessfulTimeout` of being targeted. It is _soak-stuck_ if it loses health after that but before it soaks. Each stuck or soak-stuck cluster pages SRE.

The SLO breach alert works on top of those signals:

- When `(stuck + soak_stuck) / targeted` crosses the SLO threshold for a Z in a region, the Channel controller pages SRE. `targeted` counts the distinct clusters ever targeted at that Z.
- Detection is regional, and there is no automatic local block: the alert never changes the Default Z.
- For a Z that leaves clusters stuck, the rollout self-wedges, because stuck clusters hold their slots. This caps concurrent exposure at `MAX_CONCURRENT_UPGRADES` while SRE investigates.
- For a Z that fails only partially or after soak, successful clusters free their slots and more are targeted, so exposure is bounded only by SRE response time (see Risks).

SRE resolves the alert in one of two ways:

- **A genuinely bad Z:** SRE records it as a Cincinnati exclusion (see Platform-Owned Risks). That is the only exclusion path, and it blocks the Z across all regions at once.
- **A false positive,** such as one unhealthy management cluster: SRE fixes the underlying cause, so the alert clears.

Automating the breach alert to a Cincinnati graph-data write is the target end state.

### Cross-Region Promotion

Releases are staggered across regions through the Default Z determination itself, not through a central coordinator. Each region carries a day-offset and only treats a given Z as its Default Z once that Z has been listed in the channel for at least that many days (regions can be grouped so a first group leads and later groups follow). Because every region resolves its own Default Z independently, the fleet upgrades in a staggered fashion with no coordinator and no change to the per-region controller logic.

### Fleet Variance

Clusters may differ from x.y.default-z if:

- **Upgrade in progress:** Progressive rollout is mid-flight.
- **Pinned version**: SRE has pinned a cluster or group to a specific Z (via ZOA TA). This can put a cluster ahead of x.y.default-z as well as behind it.
- **Default Z dropped below the cluster:** an exclusion moved the Default Z below the cluster's release, possibly after the cluster finished upgrading to the excluded release. The Default Z never moves a cluster backwards.
- **No Default Z:** the channel has no qualifying release, so no upgrades start until one appears.

### Monitoring & Rollback

- **Fleet visibility:** see Monitoring & Observability Requirements.
- **Rollback:** HyperShift supports rollback to a previous z-stream (not y-stream), never automated. The platform doesn't restrict `pin-version` to that boundary — it isn't validated against anything, regardless of minor (see SRE Controls) — so a rollback pin that crosses minors is on the SRE to understand and accept against HyperShift's own supported behavior; ZOA TA review is the safety mechanism, not software validation. An SRE rolls a cluster back by pinning it to an older Z (see SRE Controls).

## Y+1 Upgrade

The customer changes the channel (e.g., stable-4.21 → stable-4.22). The platform does not check Cincinnati edges or run per-cluster CVO evaluation for this. CI coverage is sourced from the live fleet: candidate testing proves that every active Y-side z-release crosses into a Y+1 release before that release is promoted (see Testing Requirements), so every version a customer could be on is already proven to make the move.

The target channel must exist and be selectable for the customer: its feature gates satisfied, its installs not closed, and a Default Z present. Beyond that, the change depends on how far it moves the cluster:

- **Same minor** (e.g. stable-4.21 → fast-4.21): always allowed.
- **Next minor:** rejected only if
  - an admin acknowledgment the target channel requires has not been provided (policy gate, not risk evaluation), or
  - the change would create an N-3 control-plane skew: a node pool would be three or more minors behind the new control plane, or reports no version.
- **Two minors:** only to an EUS channel (see EUS multi-minor hop).
- **Anything else is rejected:** a lower minor, another major, or further. HyperShift supports neither Y-stream rollback nor a control plane skipping a minor.

A platform-specific risk on the new Y's releases needs no separate check: Default Z computation already skips excluded releases. Beyond that, safety comes from progressive rollout, monitoring and rollback, not from per-cluster CVO risk evaluation.

A channel change may be made while an upgrade is in flight. That upgrade finishes first, and the new channel applies to the next one.

`.spec.channel` is the same field either way:

- The customer sets it through the API, subject to the checks above.
- SRE sets it through the channel-override ZOA TA, which skips the acknowledgment gate but no other check (see SRE Controls).

Each cluster's status shows its current Z, and the channels it can move to with the target Z for each. [Rules C1–C9](cluster-upgrades-examples.md#part-3-installs-channel-changes-and-end-of-life) define every case.

### EUS multi-minor hop

A channel change can span two minors when the target is an EUS channel (e.g. eus-4.20 → eus-4.22). EUS lets worker nodes skip the intermediate minor's reboot, but not the control plane.

- `.spec.channel` is set directly to the final channel and is never rewritten.
- The intermediate minor uses its stable channel (stable-4.21 here).
- Admission checks the acknowledgments and the skew for both the intermediate and the final minor, and requires the intermediate channel to have a Default Z. A walk stuck on an inadmissible intermediate hop would strand the cluster.
- The intermediate channel doesn't need to be selectable, since an EUS walk can pass through a minor whose installs have closed.
- Once admitted, the cluster is upgraded first to the intermediate channel's Default Z, then to the final channel's. No further checks run during the walk.

## End of life

EOL is a platform-driven channel change on a schedule, built from the same pieces. It is not in scope for EP1 and depends on customer notifications.

Each Channel CR can carry two dates:

- **`installsClosedDate`:** after this date, the channel is no longer selectable, so new installs and channel changes to it are refused. The channel keeps computing its Default Z, so existing clusters keep climbing.
- **`eolDate`:** the minor's hard end of life.

Two GitOps settings shape the schedule:

- `eolNoticeLeadTime`: how long before its flip a customer must be told.
- `eolFlipMargin`: how long before `eolDate` flips are scheduled.

For each cluster on the dying channel:

1. **Notice.** At `eolDate − eolFlipMargin − eolNoticeLeadTime`, the customer is sent a notice with the cluster's flip time, retried until delivered. The flip time is `eolDate − eolFlipMargin`, or the delivery time plus `eolNoticeLeadTime` if that is later, so every customer gets the full lead time even when notifications are delayed.
2. **Flip.** From its flip time, the EOL controller sets `.spec.channel` to the same group's next channel (two minors ahead for EUS). It does so once the cluster runs the dying channel's Default Z or newer and is not mid-upgrade. The flip skips the acknowledgment gate and the node-pool-to-control-plane skew check, but runs every other channel-change check.
3. **Hand-off.** From there the ordinary path takes over: a Y+1 upgrade, or the EUS hop.

The platform does not upgrade node pools. The notice tells the customer what they need to do before the flip to keep their workloads stable and their workers supported, and gives them the lead time to do it themselves. The flip goes ahead either way. It still won't move a pinned cluster, and it won't bypass an exclusion or CI.

SRE is paged when a cluster can't make it:

- its notice is so late that its flip time falls after `eolDate`
- at its flip time, it is pinned, the dying channel has no Default Z, or the next channel fails a check
- it is still on the channel once `eolDate` passes

SRE then fixes the cause:

- fix or clear the excluded Z, or accept the risk via ZOA TA
- remove the pin or move it forward

Pinned clusters are flagged earlier: once either date is set, their pin alert pages instead of staying silent. [Rules E1–E7](cluster-upgrades-examples.md#part-3-installs-channel-changes-and-end-of-life) define every case.

## SRE Controls

SRE can perform the following controls:

<!-- prettier-ignore -->
| Control | Scope | Mechanism | Use Case |
| --- | --- | --- | --- |
| Z-release Exclusion intervals\* <br/>(e.g. `[4.22.14, 4.22.18)`) | Fleet wide | Cincinnati Graph Data | A release fails CI, or progressive upgrades start failing |
| Channel `minVersion` floor (channel-wide hotfix) | Every cluster on the channel, per region | GitOps (Channel CR) | A critical fix (e.g. CVE) must reach the channel's clusters faster than the normal cadence (see Hotfixes) |
| Override the channel (forces a Y-stream change) | Cluster specific | ZOA TA | Forced upgrade (e.g. EOL) |
| Pin (`seaplane.io/pin-version`) to a specific Z at or above the cluster's current version <br/> (SRE must remove the pin for future upgrades.) | Cluster specific | ZOA TA | The cluster must stay at a particular z-release for special reasons or due to its special configuration |
| Pin to a specific Z below the cluster's current version (rollback) <br/> (SRE must remove the pin for future upgrades.) | Cluster specific | For now, the same pin ZOA TA, with SRE choosing the older Z by hand. A separate TA requiring additional approval is not implemented yet. | SRE determines the cluster's version must be rolled back |

\* Note that exclusion intervals apply to all channels: a blocked z-release is unavailable for installation and as an upgrade target across every channel. A cluster already upgrading to it finishes that upgrade.

A pin replaces the Default Z as the cluster's target, including in the middle of an upgrade.

- It isn't validated against anything; the controller applies it directly, in one step, regardless of minor. ZOA TA review is the safety mechanism.
- A pin naming a release that no channel lists changes nothing, and SRE is warned.
- Internal, non-production accounts can also set the pin through the API, behind a per-account feature gate (see Installation). The API rejects a pin naming an unknown release.
- Removing the pin doesn't cancel an upgrade already under way; the cluster then follows the Default Z again.
- Each pinned cluster raises an alert that is visible but doesn't page. It pages once the cluster's channel has `installsClosedDate` or `eolDate` set (see End of life).
- Pins aren't free: each distinct pinned version stays in the CI matrix while the pin exists (see Testing Requirements). Keep pins rare, temporary, and consolidated on as few versions as possible.

## Hotfixes

A hotfix is the case where a fix, typically a critical CVE or a critical bug, must reach clusters faster than the normal Default-Z cadence would deliver it. Because OCP ships as a whole release payload (see Context, Constraints), a hotfix is always a jump to a newer Z that carries the fix, never a component-level patch. There are two hotfix paths, differing only in blast radius:

- **Channel-wide hotfix (`minVersion`):** a per-region, GitOps-delivered floor on a channel's Default Z, naming the exact Z that carries the fix.
  - When the normal Default Z is below the floor, the Default Z becomes that Z, overriding both the Z-offset and the day-offset.
  - The floor Z must be listed in the channel and not excluded. It may be used before its CI result arrives, but never after a CI failure.
  - If it can't be used (excluded, failed CI, not listed, or not a valid version), the Default Z stays where the offsets put it and SRE is paged.
  - Because `minVersion` is delivered per region, SRE controls the cross-region rollout and can stagger it like any other release. The rollout is still paced by `MAX_CONCURRENT_UPGRADES`.
  - Once the normal Default Z passes the floor, normal progression resumes.
- **Cluster-specific hotfix (pin):** SRE pins a single cluster forward to the fixed z-release through a ZOA TA, without moving the rest of the fleet (see SRE Controls).

`minVersion` is reserved for genuinely urgent fixes, not routine floor-raising. Clusters held below `minVersion` by a pin are the exception the floor does not reach: `minVersion` governs Default-Z-driven clusters, so SRE must reconcile any pinned cluster that also needs the fix through the cluster-specific path above.

## Testing Requirements

Testing is the primary validation mechanism for both Z-stream and Y-stream upgrades. The goal is not to run the full OCP conformance suite, but to validate "the glue that manages our service" works across versions. Nightly testing provides 24h feedback for early detection and fast revert requests to OCP.

### Coverage

Platform must maintain automated test coverage for:

- **Installation:** Every supported z-release for all supported channels.
- **Z-stream upgrade:** every z-release currently active in the fleet, across all regions (including pinned clusters), upgraded to its minor's Default Z (validates the "any Z to any Z" assumption using live fleet state, not a fixed version matrix).
- **Y-stream upgrade:** every z-release currently active in the fleet for minor Y, across all regions (including pinned clusters), upgraded to Y+1's Default Z. Sourcing this from live production, rather than a static graph walk, is what lets a Y+1 channel change skip any runtime edge check (see Y+1 Upgrade): coverage already exists for every version a customer could actually be on. Every distinct version an SRE pins a cluster to is still live in production, so it adds a standing entry to this matrix for as long as the pin exists.
- **Feature validation:** Core platform features (ingress, node creation, KMS, HSM, storage, etc.).

### CI Testing configurations

1. **Nightly testing (\~24h feedback):** Platform runs automated tests against **accepted** OCP nightly builds. Breakage triggers immediate revert request to OCP (must be within 24h; OCP will revert without argument if caught early).
   1. ROSA V2 e2e tests
   2. Upgrade tests: every z-release currently active in the fleet (across all regions, including pinned clusters) to the nightly build.
2. **Candidate testing:** Pre-release versions vetted before entering fast/stable channels.
   1. ROSA V2 e2e tests
   2. Upgrade tests: every z-release currently active in the fleet for the same minor (across all regions, including pinned clusters) to the candidate release.
   3. Y+1 upgrade tests: every z-release currently active in the fleet for the prior minor Y (across all regions, including pinned clusters) to the candidate release, when the candidate is a Y+1 target. This is what proves Y+1 coverage before the release is ever promoted, so no cluster is ever asked to cross an untested edge.

The active z-releases come from querying the Platform API in every region. Tests drive each version transition with `pin-version`: they set it at creation to install the source Z, then change it to trigger the upgrade, so they exercise the same upgrade lifecycle and metrics as production. Each version pairing reports its own result, so one bad pairing doesn't mask the rest.

CI testing will not run on fast, stable or eus channels, as the release will have been vetted through nightly and candidate testing by that point. A release's CI result for Default Z purposes is the result of that testing for its payload.

- A run passes only when every pairing in its matrix passed. The matrix is fixed when the run starts.
- A payload's result is that of its most recent finished run.
- Results never expire, but a newer result, pass or fail, always replaces an older one.
- A run still in progress changes nothing.

[Rules V1–V3](cluster-upgrades-examples.md#part-4-ci-results) define every case.

However, the platform will monitor the installs and upgrades on new releases, and in the case of failures or regressions, it will trigger alerts that will result in adding exclusion intervals for the affected z-releases.

### Upgrade tests:

- 1\. Install current z, and wait for ready
- 2\. Deploy custom workload
- 3\. Upgrade to new z
- 4\. Run ROSA V2 e2e tests and verify custom workload.

## Platform-Owned Risks

Requirement: As a platform provider, we must be able to add platform-owned risk rules for z-releases to the Cincinnati graph.

- **Scope:** Platform-wide (not per-cluster). Example: "Don't install or upgrade ROSA V2 clusters to 4.22.17 on AWS due to issue X."
- **Fallback:** Until platform-specific graph support is available, the SLO breach alert handles automatic detection and SRE records the block as a Cincinnati exclusion interval; process-driven risk reporting plus pinned versions remain a manual SRE escape hatch.

## Monitoring & Observability Requirements

- **Fleet Z-stream distribution:** Track percentage of fleet on default-z, lag distribution by version, reasons for lag (pinned, upgrade in progress, waiting for a slot, unhealthy, stuck, soak-stuck, Default Z dropped below the cluster, no Default Z, channel disabled).
- **Channel state:** Expose each region's Default Z, excluded versions, `minVersion`, and whether the channel is selectable, per channel.
- **Upgrade success metrics:** Track upgrade success rate, time-to-rollout, SLO breach correlation with upgrades.
- **Pinned z-releases:** Expose which specific z-releases are currently pinned fleet-wide, labeled by version (not just a count). CI consumes this feed directly to decide what it does and doesn't need to keep testing for a given version. The platform doesn't need its own lever or policy for "stop testing a stale pin"; that decision lives entirely on the CI side, informed by this metric.
- **Hotfix floor compliance:** During a hotfix, track how much of the fleet is at or above the channel's `minVersion`, and time-to-full-compliance, so a CVE remediation can be reported against an SLA. This joins `seaplane_cluster_version` against `seaplane_channel_min_version`, the same way the Default Z distribution does.

## Risks

<!-- prettier-ignore -->
| Risk | Description | Mitigation |
| --- | --- | --- |
| Risk is declared and the z-default goes back one release (fallback z). | The fleet will now upgrade to the fallback z, which has not been the testing target since the release of the latest z. This is a narrow risk, because CI has previously tested the fallback z. | Test against latest z **and** the fallback z. Alternatively, all upgrades are stopped, tests are launched against previous-z and after success upgrades are resumed. NOTE: we will not opt to do this initially. |
| The SLO breach alert ratio's denominator decays in sensitivity over a version's lifetime. | `targeted` counts every cluster ever targeted at the version and never decreases, while `stuck` and `soak_stuck` drop back once a cluster succeeds or soaks. As a version accumulates successful upgrades over time, the same absolute number of new failures represents a shrinking percentage, so the alert becomes progressively less likely to fire on a later bad rollout of the same version. | Bound the ratio to a trailing window instead of each version's lifetime: count distinct clusters that were stuck or soak-stuck at any point in the window (not just right now, so one that already recovered within the window still counts), divided by how many clusters were newly targeted in that same window. `targeted` is already a monotonic count, so the windowed denominator falls out of it directly; no new metric is needed. Not implemented initially, and neither is a minimum-sample floor, so a single early failure can trip the threshold. |
| The interim exposure window between detecting a bad Z (SLO breach alert, or post-promotion monitoring) and SRE recording a Cincinnati exclusion is no longer closed automatically. | With no local exclusion latch, nothing pulls `.status.default` off a bad Z until SRE writes the Cincinnati exclusion. Self-wedging bounds exposure only for the stuck/soak-stuck failure modes the SLO ratio detects; a Z that fails partially or only after soak frees slots as clusters succeed, so the eligible fleet can keep cycling onto it during the SRE response window. | Accepted trade-off of making Cincinnati the single exclusion store. Bounded in practice by SRE paging response, and for post-soak regressions by post-promotion monitoring (see Testing Requirements). Automating the breach-to-Cincinnati write (target end state) closes the window without reintroducing a second exclusion store. |
