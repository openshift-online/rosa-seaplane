# ROSA V2 Cluster Upgrades

**Last updated** 2026-12-18

## Summary

Customers choose an upgrade channel and manage their own node pools. Each region selects a target release (the **Default Z**) for each channel and upgrades eligible control planes as capacity becomes available.

## Context

OpenShift Container Platform (OCP) ships fixes in complete release images. Even a fix for one component requires a cluster upgrade. Waiting six to eight weeks to adopt a release can leave clusters exposed to known vulnerabilities.

ROSA needs to deliver fixes promptly, limit how many clusters encounter a regression at once, and let site reliability engineers (SREs) intervene without direct cluster access. Each region must be able to schedule upgrades independently.

## Alternatives Considered

- **Check every cluster's upgrade path at runtime.** The Cluster Version Operator (CVO) reports risks for individual clusters. The [managed fleet design notes](https://docs.google.com/document/d/1wYr-MW_r0i_tftD9rNM0HIfuU_BcbqUghdZno6F5yYM/edit?tab=t.0) explain why ROSA uses fleet-wide testing instead. Cincinnati may also lack an edge to the exact release a region selects.
- **Let customers choose a patch release.** Every additional version in use adds a source release to the CI test matrix. Unrestricted patch selection would make it impractical to test all active versions.
- **Let customers upgrade early.** The controller already schedules upgrades as soon as the release qualifies and capacity is available. An early opt-in would bypass the regional delay.

## Design Rationale

Cincinnati lists available releases and the upgrade paths between them. An edge across minor versions can point to the newest patch available when OCP promoted the source release. The destination a region selects today may be different.

ROSA tests upgrades to the target release from versions that clusters run or have pinned in any region. This allows the Upgrade controller to schedule both patch and minor upgrades without querying Cincinnati for each path or evaluating each cluster's CVO risk report.

## Consequences

### Positive

- Regions can stagger upgrades without a central scheduler.
- A common target per channel limits the number of versions CI must test.
- A scheduled channel change at end of life (EOL) uses the same upgrade process as a customer request.

### Negative

- Each distinct pinned release stays in the CI matrix for as long as the pin exists.
- A Cincinnati exclusion can affect other consumers of the graph. [Platform-Owned Risks](#platform-owned-risks) describes the scope.
- A long history of successful upgrades can hide a recent increase in failures. The [risks](#risks) section describes the limits of the alert.

## Cross-Cutting Concerns

### Reliability

An upgrade that stalls retains its slot. When all slots are occupied, new upgrades must wait. Partial failures can still spread while SRE investigates.

### Security

SRE uses Zero Operator Access (ZOA) Trusted Actions to change a cluster's channel, pin a release, roll back a cluster or exclude a release in Cincinnati. Changing the hotfix floor for an entire channel requires a reviewed GitOps pull request.

## Resources

- [OCP Upgrade Graph](https://access.redhat.com/labs/ocpupgradegraph/update_path)
- [OCP Release Status](https://amd64.ocp.releases.ci.openshift.org/)
- [Cluster upgrade rules and examples](cluster-upgrades-examples.md)

## Terminology

In `4.20.14`, the major version is `4`, the minor version (Y) is `20` and the patch number (Z) is `14`. A Z-stream upgrade changes the patch number. A Y+1 upgrade moves the control plane to the next minor version.

- A **channel** groups releases by minor version and stability tier, such as `stable-4.20` or `fast-4.21`.
- The **Default Z** is the release a region selects for a channel. The Channel controller records it in `.status.default` on the region's Channel custom resource (CR).
- A **pin** is the `seaplane.io/pin-version` label on a Cluster. It selects a specific release for that cluster.
- An upgrade is **in flight** from the time the controller assigns a target until the attempt ends. It occupies one regional upgrade slot.
- An upgrade has **soaked** when the cluster has stayed healthy on the target release for `minReadyDuration`.
- **Limited Support (LS)** means the cluster has reduced support guarantees, for example while it needs customer action.

## Design Principles

The Channel controller selects a target for each channel. The Upgrade controller decides when each cluster can start. A change to the channel's default affects future upgrades. It does not redirect an upgrade already in progress.

### Default Z

Two settings determine when a release can become the default.

| Setting    | Scope   | Effect                                                                                                |
| ---------- | ------- | ----------------------------------------------------------------------------------------------------- |
| Z-offset   | Channel | Subtract this number from the newest listed patch number to get the upper bound for normal selection. |
| Day-offset | Region  | Require the release to have been listed in this channel for at least this many 24-hour days.          |

The initial Z-offset is 1 for stable and Extended Update Support (EUS) channels and 0 for fast channels. A larger offset gives a release more time in use across the OCP fleet but delays fixes. The platform can adjust the offset for each channel.

Start with the newest listed patch, even if it is excluded, failed CI or is too new for the region. Apply the Z-offset, then search downwards from that upper bound. Choose the newest release that meets all three conditions.

1. The channel lists exactly one image for the release.
2. That image passed ROSA V2 CI and Cincinnati has no exclusion for the release.
3. The release meets the region's day-offset in this channel.

For example, `stable-4.20` lists `4.20.13`, `4.20.14` and `4.20.15`. With a Z-offset of 1 and a day-offset of 0, the upper bound is `4.20.14`. Assume all three images passed CI.

| Excluded release | Default Z | Reason                                                                                  |
| ---------------- | --------- | --------------------------------------------------------------------------------------- |
| None             | `4.20.14` | This is the newest release within the upper bound.                                      |
| `4.20.15`        | `4.20.14` | The newest listed patch still determines the upper bound.                               |
| `4.20.14`        | `4.20.13` | The controller searches older releases when the release at the upper bound is excluded. |

Nightly and candidate releases can share a patch number. For these channels, the Z-offset counts positions in semantic version order. Nightlies sort by build time. Candidates progress from `ec` to `rc` to general availability.

A [hotfix](#hotfixes) can override both offsets. If no release qualifies, the channel has no default. Customers cannot select it and the controller cannot start upgrades through it. If the release source or CI feed is unreadable, the controller retains the previous default and warns SRE. [Rules D1–D9](cluster-upgrades-examples.md#part-1-channels-and-default-z) cover these cases.

### Channels

Each region discovers channels from Cincinnati and accepted nightly builds from Sippy. The first GitOps allowlist entry whose regular expression matches the entire channel name supplies its settings. These include feature gates, the Z-offset, `minVersion`, required acknowledgements and EOL dates.

The Channel controller keeps a CR for each matching channel, even after the channel disappears from the source or the allowlist. It records those changes separately in the `Listed` and `Allowed` conditions. If either is false, the controller disables the channel and clears its default. Existing clusters stay on the channel. The controller resumes selection when both conditions are true again.

For a disabled channel or a channel without a default, the platform pages SRE if the channel is public and at least one cluster uses it, including as an intermediate step in an EUS upgrade. Otherwise it warns SRE. See [rules G1–G4](cluster-upgrades-examples.md#channel-discovery).

## Installation

Every create request must name a channel. The API lists the channels available to the account. A channel is selectable if it is enabled, the account has the required feature gates, the channel still accepts installs and it has a Default Z.

By default, the cluster installs that release. Internal accounts in non-production environments can receive separate feature gates for these controls.

| Control                                                   | Effect                                                                             |
| --------------------------------------------------------- | ---------------------------------------------------------------------------------- |
| Raw image at install (`spec.hostedCluster.release.image`) | Pass the image to OCP without validation. Subsequent upgrades follow the channel.  |
| Private channel access                                    | Allow selection of channels such as nightly and candidate.                         |
| Pin at install or later                                   | Install or target a specific known release, including one that CI has yet to test. |
| Disable automatic upgrades                                | Prevent new upgrades to the channel target. A pin can still trigger an upgrade.    |

These controls still require a selectable channel. The API rejects a request that specifies both a raw image and a pin. Customer accounts cannot use these controls. SRE can pin customer clusters through a Trusted Action. See [rules N1–N4](cluster-upgrades-examples.md#part-3-installs-channel-changes-and-end-of-life).

## Automatic Z-upgrades

An unpinned cluster with automatic upgrades enabled can start an upgrade when its channel target is newer than its current release and the cluster is healthy. A healthy cluster reports the expected release, is Available and is not Degraded. If poor health delays an upgrade for longer than `unhealthyUpgradeWarnAfter`, the platform warns SRE in addition to the cluster's usual health alerts.

Limited Support clusters follow the same rules. Keeping them current limits their exposure to known vulnerabilities and keeps their versions within CI coverage. SRE can pin a cluster that must remain on a particular version. A pin can also start an upgrade on an unhealthy cluster, for example to recover from a failed upgrade.

### Progressive Rollout

`MAX_CONCURRENT_UPGRADES` limits the number of clusters a region can upgrade at once. The controller assigns free slots in this order.

1. Clusters waiting for a pinned release.
2. Clusters completing the second step of an EUS upgrade.
3. All other eligible clusters.

Within each group, the longest wait takes priority. The lower cluster ID breaks a tie.

Once the cluster reports healthy on the target, the soak period starts. If the cluster loses health, the full period starts again when health returns. The cluster releases its slot when the upgrade soaks or someone requests cluster deletion. A new pin can replace the target and reuse the slot. A timeout, an exclusion or a change to the default never frees a slot.

The platform pages SRE for either failure.

- **Stuck** means the cluster did not become healthy on the target within `upgradeSuccessfulTimeout` after the controller assigned the target.
- **Soak-stuck** means the cluster became healthy on the target but lost health before completing the soak. The alert remains active while the cluster repeats the soak.

The Channel controller also pages SRE when `(stuck + soak_stuck) / targeted` crosses the service level objective (SLO) threshold for a release in a regional channel. The denominator counts distinct clusters ever targeted for that release. An alert alone leaves the default unchanged.

If a release causes the failures, SRE records a [Cincinnati exclusion](#platform-owned-risks). If the release is sound, SRE addresses the underlying fault, such as an unhealthy management cluster. [Rules L1–L12](cluster-upgrades-examples.md#part-2-upgrade-lifecycle) define the conditions, timing and metrics.

### Cross-Region Promotion

Regions can adopt the same release on different days. Suppose both regions use a Z-offset of 0 and a new release passes CI and all other checks. A region with a day-offset of 0 can select it immediately. A region with a day-offset of 3 must wait until the release has been listed in that channel for three full days. Neither region waits for a signal from the other.

### Fleet Variance

A cluster can lag behind its default while it waits for a slot, recovers its health or completes an upgrade. A pin can place it ahead of or behind the default. If an exclusion lowers the default, clusters already on a newer release keep running it until the default advances past it or SRE intervenes.

### Monitoring & Rollback

A lower default never triggers a rollback. HyperShift supports rollback within a minor version. SRE must review the target and [pin the cluster](#sre-controls) to the older patch. The pin mechanism does not enforce the minor-version boundary.

## Y+1 Upgrade

Customers request a minor upgrade by changing `.spec.channel` through the API. For example, a customer running `4.20.14` can request `stable-4.21`. If the region's default for that channel is `4.21.7`, the Upgrade controller targets `4.21.7` when the cluster is eligible.

The destination must be [selectable](#installation). The API compares the destination minor with the version the cluster is running.

| Requested change                                             | Admission checks                                                                       |
| ------------------------------------------------------------ | -------------------------------------------------------------------------------------- |
| Same channel                                                 | No change.                                                                             |
| Same minor, different channel                                | No further checks.                                                                     |
| Next minor                                                   | Require the destination's administrator acknowledgements and check node pool versions. |
| Two minors ahead                                             | Allow only an EUS destination. Check both steps as described below.                    |
| Earlier minor, different major or more than two minors ahead | Reject the request.                                                                    |

The version skew check fails if any node pool reports no version, runs a different major version or would be three or more minors behind the control plane. A cluster with no node pools passes. SRE can use a channel override to skip the acknowledgements. All other checks still apply to that override.

A channel change during an upgrade takes effect on the next attempt. The current attempt keeps its target. Cluster status shows the running release and the target release for each available channel. See [rules C1–C9](cluster-upgrades-examples.md#part-3-installs-channel-changes-and-end-of-life).

<a name="eus-multi-minor-hop"></a>

### EUS upgrades across two minor versions

A customer moving from `eus-4.20` to `eus-4.22` sets `.spec.channel` to `eus-4.22` once. The control plane upgrades first to the Default Z of `stable-4.21` and then to the Default Z of `eus-4.22`. Workers can skip the intermediate reboot. The platform never changes node pool versions.

At admission, the API checks acknowledgements and node pool version skew for both minors. The intermediate stable channel must have a default, even if it has closed to new installs. It need not be selectable. The controller does not repeat the admission checks between steps.

## End of life

Before a channel reaches end of life (EOL), the platform plans to move its clusters to the next channel in the same group. For example, `stable-4.20` moves to `stable-4.21` and `eus-4.20` moves to `eus-4.22`. This process depends on customer notifications and is outside the scope of EP1.

### Schedule and notice

A channel can have two dates. From `installsClosedDate`, the API refuses new installs and requests to switch to the channel. Existing clusters continue to receive patch upgrades. `eolDate` marks the end of support for the minor version.

The platform plans to change the channel `eolFlipMargin` before EOL. It starts sending notices `eolNoticeLeadTime` before that change and retries failed deliveries. Until the customer receives the notice, the cluster has no scheduled change. To give each customer the full notice period, the platform schedules the change for the later of these two times.

- The planned time (`eolDate − eolFlipMargin`).
- The time the customer received the notice plus `eolNoticeLeadTime`.

For example, with a 10-day margin and 30 days' notice, the platform first sends the notice 40 days before EOL. If delivery succeeds only 25 days before EOL, the earliest change is five days after EOL. SRE receives a page because the change will miss the deadline.

### What changes

Customers are responsible for upgrading their node pools. The notice tells them when the channel will change and which node pools they should upgrade to keep their workers supported. The channel change proceeds even if the workers still run an older version.

At or after the scheduled time, the EOL controller can update `.spec.channel` once the cluster meets all of these conditions.

- It is unpinned and has no upgrade in progress.
- The retiring channel has a Default Z and the cluster runs that release or a newer one.
- The next channel is selectable and within the allowed version range. An EUS upgrade also needs a default on the intermediate stable channel.

The EOL controller skips the administrator acknowledgement and node pool version skew checks. Release exclusions and CI requirements still apply. If the channel change is blocked, the cluster stays on its current channel, even after EOL. Once the channel changes, the Upgrade controller performs the usual one- or two-step upgrade.

For example, a node pool running `4.18` would block a customer's request to move from `stable-4.20` to `stable-4.21`. At EOL, the same cluster can move to `stable-4.21` while the node pool stays on `4.18`. See [example F8](cluster-upgrades-examples.md#end-of-life-examples).

### When SRE is paged

- A cluster is pinned and either `installsClosedDate` or `eolDate` has been set.
- The scheduled time falls after EOL, or the notice is still undelivered after `eolDate − eolNoticeLeadTime`.
- At or after the scheduled time, the retiring channel has no default, the cluster is pinned or the destination fails a required check.
- The cluster remains on the retiring channel at EOL.

Before EOL, an upgrade in progress or a wait to reach the current default does not by itself trigger a page. SRE can remove or advance a pin, resolve an exclusion, or use a Trusted Action to accept the risk explicitly. See [rules E1–E7](cluster-upgrades-examples.md#part-3-installs-channel-changes-and-end-of-life).

## SRE Controls

| Action                     | Scope                                    | How to apply it                                                                                                                   |
| -------------------------- | ---------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------- |
| Exclude a release or range | All channels and regions using the graph | Use a ZOA Trusted Action to record the exclusion in Cincinnati. For example, `[4.22.14, 4.22.18)` excludes patches 14 through 17. |
| Set a hotfix floor         | One channel in one region                | Change `minVersion` in GitOps and submit the change for review.                                                                   |
| Override a channel         | One cluster                              | Use a Trusted Action to set `.spec.channel` without requiring customer acknowledgements.                                          |
| Pin a release              | One cluster                              | Use a Trusted Action to set `seaplane.io/pin-version` to the current or a newer release.                                          |
| Roll back a release        | One cluster                              | Use the same pin action to select an older patch. The proposed rollback action requiring additional approval is not implemented.  |

A pin takes precedence over the channel default. The controller targets the pinned release directly, even across minor versions. It does not check whether that upgrade or rollback path is supported. SRE must review the path before applying the pin.

If no channel in the region lists the pinned release with an image, the controller leaves the target unchanged and warns SRE. The internal API rejects requests for unknown pins.

Remove a pin when the cluster can resume automatic upgrades. Removing it does not cancel an upgrade already in progress. Each pinned cluster raises a warning that becomes a page when the channel has an install closure date or an EOL date. Keep pins temporary and use as few distinct versions as possible to limit the number of upgrades CI must test.

## Hotfixes

To deliver an urgent security or bug fix, select the OCP patch release that contains it. For one cluster, SRE pins the fixed release. For a channel, SRE sets `minVersion` in each affected region.

If the usual default is below `minVersion` or there is no default, the controller considers the exact release named by `minVersion`. The channel must list it with exactly one image. An exclusion or failed CI run disqualifies it. A missing CI result is allowed for this release.

- If the release qualifies, it becomes the default immediately, regardless of either offset.
- If the version is invalid, missing from the channel or ineligible, the controller keeps the result of normal selection, which may be no default, and pages SRE.
- When the usual default reaches or exceeds `minVersion`, normal selection applies.

SRE can stagger the change across regions. The regional concurrency limit still applies. A cluster pinned below the floor needs a separate pin change to receive the fix.

## Testing Requirements

### Coverage

The ROSA suite tests installation, upgrades, ingress, node creation, key management, hardware security modules and storage across OCP releases. It does not require the full OCP conformance suite.

CI must cover installs of every supported release in each channel. Within a minor version, the platform must be able to upgrade from any active patch to any other patch. CI tests each active patch against the default for its minor and the default for the next minor. CI queries the Platform API in every region for all releases that clusters run or have pinned, including pins that have yet to take effect.

### CI testing configurations

Each run tests a single target payload. At the start of each run, CI records the source releases and removes the target from that list. It tests a fresh install of the target and an upgrade from each source.

| Target               | Upgrade sources                                                                               | When to run                                                                                                                      |
| -------------------- | --------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------- |
| Accepted OCP nightly | Active releases on the same minor                                                             | Run the ROSA V2 end-to-end suite on accepted builds. Request a revert from OCP within 24 hours if a regression breaks the tests. |
| Candidate            | Active releases on the same minor, plus the previous minor when the candidate is a Y+1 target | Run the suite before promotion to fast or stable.                                                                                |

Fast, stable and EUS channels use the result for the same payload from nightly or candidate testing. Promotion does not trigger a repeat of the suite.

A run fails as soon as one pairing fails. It passes when all pairings pass. The most recent completed run determines the payload's result. A pending run leaves the previous result in place. Results do not expire. A payload with no completed run has no result. See [rules V1–V3](cluster-upgrades-examples.md#part-4-ci-results).

### Upgrade tests

For each source and target pair, CI uses an internal test account to exercise the production upgrade process and its metrics.

1. Pin the source release at install and wait for the cluster to become ready.
2. Deploy a test workload.
3. Change the pin to the target release and wait for the upgrade.
4. Run the ROSA V2 end-to-end tests, verify the workload and report the result for this pair.

## Platform-Owned Risks

SRE can exclude a release from new installations and automatic upgrades across all channels. The Channel controller recognizes a platform-specific risk, an exclusion interval containing the version, or a Cincinnati `blocked-edges` entry targeting it. Even if the entry's `from` pattern matches only some source versions, the controller excludes the target from default selection for all sources. An exclusion does not interrupt an upgrade already in progress.

Today, an exclusion in the shared graph can affect clusters outside ROSA HCP. The [Targeted Update Edge Blocking proposal](https://github.com/openshift/enhancements/blob/master/enhancements/update/targeted-update-edge-blocking.md#fleet) describes a `Fleet` condition for `matchingRules` that would restrict an exclusion to the ROSA HCP fleet. The design assumes an OCP target of Q1 2027 for that capability.

## Monitoring & Observability Requirements

Operators need to see which clusters received a release and which ones still need attention.

- **Fleet versions.** Report the percentage of clusters at their default and the distribution by version. Distinguish pins, queued or active upgrades, unhealthy clusters, stuck or interrupted upgrades, a lower or absent default, and disabled channels.
- **Channel state.** Show each region's default, exclusions, `minVersion` and whether customers can select the channel.
- **Upgrade outcomes.** Measure success rate and rollout duration. Correlate service level breaches with upgrades and monitor new installations and upgrades for regressions after promotion.
- **Pins.** Report each pinned version across the fleet so CI can decide when to stop testing it.
- **Hotfix coverage.** Join `seaplane_cluster_version` with `seaplane_channel_min_version` to measure the fraction of clusters at or above the floor. Track the time to full coverage against the remediation deadline.

## Risks

### An exclusion lowers the default

When an older patch becomes the default again, the controller uses its previous CI result. That run may have missed versions that clusters now use. Two possible improvements are to test both the default and its fallback during each run, or to pause upgrades while CI retests the fallback.

### Past successes can hide recent failures

The denominator in the SLO alert grows over the lifetime of a release. The numerator falls as clusters recover. A single failure early in a rollout can trigger a page, while the same number of failures later may go undetected.

One proposed change would count distinct clusters that were stuck or soak-stuck at any point in a trailing window, including those that recovered. It would divide that count by the number of clusters newly targeted in the same window, using the existing cumulative counter. The initial design has neither a time window nor a minimum sample size.

### More clusters can upgrade before SRE excludes a release

If every upgrade stalls, occupied slots stop the rollout. If only some clusters fail, or failures appear after the soak, healthy clusters free slots and the rollout continues. Exposure then depends on how quickly monitoring detects the problem and SRE records the exclusion in Cincinnati. The proposed automation would record the exclusion when the alert fires. Until then, SRE must do it manually.
