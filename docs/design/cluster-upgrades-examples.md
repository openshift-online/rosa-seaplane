# Cluster Upgrades: Rules and Examples

The [ROSA V2 cluster upgrade design](cluster-upgrades.md) describes how the platform selects and rolls out releases. Use these rules to check a particular decision.

1. [Which releases can a channel offer?](#part-1-channels-and-default-z)
2. [When does a cluster upgrade, and which cluster goes next?](#part-2-upgrade-lifecycle)
3. [Which channel can a cluster use at install, after a requested change or at end of life?](#part-3-installs-channel-changes-and-end-of-life)
4. [Which CI result applies to a release image?](#part-4-ci-results)
5. [Which properties must hold across the fleet?](#part-5-invariants)

Each example cites the rules that determine its outcome. When a rule changes, review the examples that cite it. The Go tests read the example tables directly, so keep their headings and column order intact.

**Reading the tables**

- Unless stated otherwise, `13` means `4.20.13` on `stable-4.20`.
- In Part 1, assume an unannotated release passed CI, has no Cincinnati exclusion and has been listed in the channel for at least 30 days. Annotations such as _(excluded)_, _(CI failed)_, _(no CI result)_ and _(2 days old)_ override those assumptions. Age counts time listed in that channel.
- Part 1 assumes at least one cluster uses the channel and the channel requires no feature gate, unless the row says otherwise.
- **–** means unset. **none, blocked** means the channel has no default and customers cannot select it (D8).
- **(page)** means SRE receives an urgent alert. **(warn)** means SRE receives a non-urgent warning.

## Part 1: Channels and Default Z

The Default Z is the release a region selects for a channel. These rules also cover nightly and candidate channels, where several releases can share a patch number (D4).

### Controls and circumstances

| Input                          | Set by                             | Circumstances, with examples                                                                                                                                                                                                                                                                           | Rules      |
| ------------------------------ | ---------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | ---------- |
| Releases listed in the channel | Cincinnati                         | several (#1) · one (#26) · none (#29) · a gap in patch numbers (#28) · one version with two images (#46)                                                                                                                                                                                               | D2, D4, D5 |
| Exclusions                     | SRE, in Cincinnati                 | none (#1) · platform-specific risk (#3) · exclusion interval (#7, #8) · `blocked-edges` entry for only some `from` versions (#47) · added after the release became the default (#11, #12)                                                                                                              | D2         |
| CI result per release          | CI                                 | passed (#1) · failed (#14, #15) · no result (#16)                                                                                                                                                                                                                                                      | D2, D7     |
| Time listed in this channel    | Cincinnati                         | longer than the day-offset (#17) · exactly the day-offset (#19) · shorter (#18, #23) · listed longer in another channel (#25)                                                                                                                                                                          | D3         |
| Z-offset                       | GitOps, per channel                | 0 (#1) · 1 (#2) · 2 or more (#28) · reaching past the oldest release (#26, #27) · counted from an ineligible newest release (#4, #22, #48)                                                                                                                                                             | D4         |
| Day-offset                     | GitOps, per region                 | 0 (#17) · positive (#18) · different in two regions (#20, #21)                                                                                                                                                                                                                                         | D3         |
| `minVersion`                   | GitOps, per region and channel     | unset (#1) · at or below the normal candidate (#30, #31, #43) · above it (#32, #33) · no normal candidate (#41) · floor release excluded (#35, #36, #42) · floor release CI failed (#38, #40) · floor release has no CI result (#39) · floor release not listed (#34, #37) · not a valid version (#45) | D6, D7     |
| Channel access                 | GitOps feature gates               | public (#9) · requires a feature gate (#50)                                                                                                                                                                                                                                                            | D8         |
| Clusters using the channel     | customers                          | at least one (#9) · none (#49)                                                                                                                                                                                                                                                                         | D8         |
| Channel kind                   | Cincinnati, or Sippy for nightlies | numbered x.y.z (#1) · nightly (#61) · candidate (#65)                                                                                                                                                                                                                                                  | D4, G2     |
| Source availability            | –                                  | Cincinnati, Sippy or CI results unreadable (#44, #67)                                                                                                                                                                                                                                                  | D1         |
| Other signals                  | –                                  | SLO breach alert firing (#13)                                                                                                                                                                                                                                                                          | D9         |

### Rules

**D1. Unreadable sources.** If the Channel controller cannot read the release source (G2) or CI results, it keeps the current default. A channel that never had a default still has none. SRE receives a warning until both sources are readable. The remaining selection rules apply only when both sources are available.

**D2. Eligible release.** The channel must list exactly one image for the release, CI must have passed for that image (V3), and Cincinnati must have no exclusion for the release. A missing CI result leaves the release ineligible.

Cincinnati excludes a release if any of the following applies.

- A platform-specific risk names the release.
- An exclusion interval includes the release.
- A `blocked-edges` entry targets the release, regardless of its `from` pattern.

**D3. Release age.** The region's day-offset is the minimum time a release must have been listed in this channel, in 24-hour days. A release meets the requirement at exactly that age. A day-offset of zero allows any age. Time in other channels does not count.

**D4. Upper bound.** The tables call the upper bound for normal selection the “landing point”. Start with the newest listed release, even if it is ineligible, and subtract the Z-offset from its patch number. The result can fall in a gap between listed patches. If the channel is empty or the result is below the oldest listed patch, no release qualifies for normal selection.

Nightly and candidate channels can list multiple releases with the same patch number. Sort them by semantic version, which orders nightlies by build time and candidates from ec through rc to GA. Count back from the newest release by the Z-offset, one position per listed release. If the offset exceeds the number of earlier releases, no release qualifies for normal selection.

**D5. Normal candidate.** Select the newest listed release at or below the upper bound that meets D2 and D3. If none qualifies, there is no normal candidate.

**D6. Normal selection.** If `minVersion` is unset, use the normal candidate as the default or apply D8 if there is no candidate.

If `minVersion` is set, use the normal candidate only if it meets or exceeds `minVersion`. If it falls below `minVersion` or is missing, apply D7.

**D7. Hotfix floor.** Check the exact release named by `minVersion`. Use that release as the default regardless of either offset if it meets all three conditions.

- The channel lists exactly one image for the release.
- No Cincinnati exclusion applies.
- CI passed for the image or has no result. A failed result disqualifies it.

If the floor cannot be met, use the normal candidate, or apply D8 if there is none. Page SRE until the floor can be met. Invalid versions and versions absent from the channel also trigger this fallback.

**D8. No default.** The Channel controller clears `.status.default` and sets `Selectable` to `False` with reason `NoDefault`. The channel disappears from the list of customer choices. The API rejects installs and channel changes to it. Existing clusters stay on the channel, but the controller cannot start an upgrade through it.

If the channel requires no feature gate and at least one cluster uses it, page SRE while it has no default. Count both clusters on the channel and those that need it for an intermediate step of an Extended Update Support (EUS) upgrade (C8). Otherwise warn SRE. When the channel has a default again, it becomes selectable unless another restriction applies (G4).

**D9. Other signals.** The controller uses the previous default only during a source outage (D1). Neither the SLO breach alert nor the state of any cluster affects selection.

### Examples

| #   | Releases in channel (oldest → newest)                                                    | Z-offset | Day-offset | minVersion                    | Default              | Rules                                                                                 |
| --- | ---------------------------------------------------------------------------------------- | -------- | ---------- | ----------------------------- | -------------------- | ------------------------------------------------------------------------------------- |
| 1   | 13, 14, 15                                                                               | 0        | 0          | –                             | 15                   | D4, D5                                                                                |
| 2   | 13, 14, 15                                                                               | 1        | 0          | –                             | 14                   | D4, D5                                                                                |
| 3   | 13, 14, 15 _(excluded)_                                                                  | 0        | 0          | –                             | 14                   | D2, D5                                                                                |
| 4   | 13, 14, 15 _(excluded)_                                                                  | 1        | 0          | –                             | 14                   | D4: the landing point counts from 15 although it is excluded                          |
| 5   | 13, 14 _(excluded)_, 15                                                                  | 1        | 0          | –                             | 13                   | D5: never above the landing point, so eligible 15 is not chosen                       |
| 6   | 12, 13 _(excluded)_, 14 _(excluded)_, 15                                                 | 1        | 0          | –                             | 12                   | D5                                                                                    |
| 7   | 13, 14 _(excluded)_, 15 _(excluded)_, 16 _(excluded)_, 17 _(excluded)_, 18               | 0        | 0          | –                             | 18                   | D2: the interval `[4.20.14, 4.20.18)` excludes 14 to 17                               |
| 8   | 13, 14 _(excluded)_, 15 _(excluded)_, 16 _(excluded)_, 17 _(excluded)_, 18               | 1        | 0          | –                             | 13                   | D2, D5                                                                                |
| 9   | 13 _(excluded)_, 14 _(excluded)_, 15                                                     | 1        | 0          | –                             | none, blocked (page) | D5, D8                                                                                |
| 10  | 13 _(excluded)_, 14 _(excluded)_, 15 _(excluded)_                                        | 0        | 0          | –                             | none, blocked (page) | D5, D8                                                                                |
| 11  | 13, 14, 15 _(excluded; was the default)_                                                 | 0        | 0          | –                             | 14                   | D2, D5, D9                                                                            |
| 12  | 13, 14 _(excluded; was the default)_, 15                                                 | 1        | 0          | –                             | 13                   | D5, D9                                                                                |
| 13  | 13, 14, 15 _(SLO breach alert firing)_                                                   | 0        | 0          | –                             | 15                   | D9                                                                                    |
| 14  | 13, 14, 15 _(CI failed)_                                                                 | 0        | 0          | –                             | 14                   | D2                                                                                    |
| 15  | 13 _(CI failed)_, 14 _(CI failed)_, 15 _(CI failed)_                                     | 0        | 0          | –                             | none, blocked (page) | D2, D8                                                                                |
| 16  | 13, 14, 15 _(no CI result)_                                                              | 0        | 0          | –                             | 14                   | D2: no result is not a pass                                                           |
| 17  | 13, 14, 15 _(1 day old)_                                                                 | 0        | 0          | –                             | 15                   | D3: every release is aged at day-offset 0                                             |
| 18  | 13, 14, 15 _(1 day old)_                                                                 | 0        | 2          | –                             | 14                   | D3, D5                                                                                |
| 19  | 13, 14, 15 _(2 days old)_                                                                | 0        | 2          | –                             | 15                   | D3: exactly the day-offset counts                                                     |
| 20  | 13, 14, 15 _(2 days old)_                                                                | 0        | 1          | –                             | 15                   | D3 (region A)                                                                         |
| 21  | 13, 14, 15 _(2 days old)_                                                                | 0        | 5          | –                             | 14                   | D3, D5 (region B, same releases as #20)                                               |
| 22  | 13, 14 _(3 days old)_, 15 _(1 day old)_                                                  | 1        | 2          | –                             | 14                   | D4: the landing point counts from 15 although it is too new; D5                       |
| 23  | 13, 14 _(1 day old)_, 15 _(1 day old)_                                                   | 1        | 2          | –                             | 13                   | D3, D5                                                                                |
| 24  | 13 _(1 day old)_, 14 _(1 day old)_, 15 _(1 day old)_                                     | 0        | 2          | –                             | none, blocked (page) | D5, D8                                                                                |
| 25  | 13, 14, 15 _(1 day old in stable-4.20; 10 days old in fast-4.20)_                        | 0        | 3          | –                             | 14                   | D3: only time in this channel counts                                                  |
| 26  | 15                                                                                       | 1        | 0          | –                             | none, blocked (page) | D4: 15 − 1 = 14 is below the oldest listed patch; D8                                  |
| 27  | 13, 14                                                                                   | 3        | 0          | –                             | none, blocked (page) | D4, D8                                                                                |
| 28  | 11, 12, 13, 15 _(14 never in the channel)_                                               | 2        | 0          | –                             | 13                   | D4: 15 − 2 = 13                                                                       |
| 29  | _(no releases)_                                                                          | 0        | 0          | –                             | none, blocked (page) | D4, D8                                                                                |
| 30  | 13, 14, 15                                                                               | 1        | 0          | 13                            | 14                   | D6                                                                                    |
| 31  | 13, 14, 15                                                                               | 1        | 0          | 14                            | 14                   | D6                                                                                    |
| 32  | 13, 14, 15                                                                               | 1        | 0          | 15                            | 15                   | D7: the floor overrides the Z-offset                                                  |
| 33  | 13, 14, 15 _(1 day old)_, 16 _(1 day old)_                                               | 0        | 2          | 15                            | 15                   | D7: the floor overrides the day-offset and lands on the floor release, not the newest |
| 34  | 13, 15 _(1 day old)_, 16 _(1 day old)_                                                   | 0        | 2          | 14                            | 13 (page)            | D7: 14 is not listed; D5                                                              |
| 35  | 13, 14, 15 _(excluded)_, 16                                                              | 1        | 0          | 15                            | 14 (page)            | D7: the floor release is excluded                                                     |
| 36  | 13, 14, 15 _(excluded)_                                                                  | 1        | 0          | 15                            | 14 (page)            | D7                                                                                    |
| 37  | 13, 14, 15                                                                               | 1        | 0          | 16                            | 14 (page)            | D7: 16 is not listed                                                                  |
| 38  | 13, 14, 15 _(CI failed)_, 16                                                             | 3        | 0          | 15                            | 13 (page)            | D7: the floor release failed CI; D4, D5                                               |
| 39  | 13, 14, 15 _(no CI result)_, 16                                                          | 3        | 0          | 15                            | 15                   | D7: a missing CI result does not block the floor release                              |
| 40  | 13, 14, 15 _(CI failed)_, 16 _(1 day old)_                                               | 0        | 2          | 15                            | 14 (page)            | D5, D7                                                                                |
| 41  | 13 _(1 day old)_, 14 _(1 day old)_, 15 _(1 day old)_                                     | 0        | 2          | 14                            | 14                   | D7: applies when there is no normal candidate                                         |
| 42  | 13, 14, 15 _(excluded; was the default)_                                                 | 1        | 0          | 15                            | 14 (page)            | D7, D9                                                                                |
| 43  | 13, 14, 15, 16, 17                                                                       | 1        | 0          | 15                            | 16                   | D6                                                                                    |
| 44  | _(Cincinnati unreachable; the default was 14)_                                           | 1        | 0          | –                             | 14 (warn)            | D1                                                                                    |
| 45  | 13, 14, 15                                                                               | 1        | 0          | `4.20` _(not a full version)_ | 14 (page)            | D7                                                                                    |
| 46  | 13, 14, 15 _(listed twice, with two different images)_                                   | 0        | 0          | –                             | 14                   | D2                                                                                    |
| 47  | 13, 14, 15 _(blocked only for upgrades from 10–12)_                                      | 0        | 0          | –                             | 14                   | D2: any `blocked-edges` entry targeting 15 excludes it                                |
| 48  | 13, 14, 15 _(CI failed)_                                                                 | 1        | 0          | –                             | 14                   | D4: the landing point counts from 15 although it failed CI; D5                        |
| 49  | 15 _(no cluster uses the channel)_                                                       | 1        | 0          | –                             | none, blocked (warn) | D4, D8: a new stable channel with one release does not page                           |
| 50  | 13 _(excluded)_, 14 _(excluded)_, 15 _(excluded)_; _the channel requires a feature gate_ | 0        | 0          | –                             | none, blocked (warn) | D5, D8                                                                                |

### Channel discovery

**Controls and circumstances**

| Input                                     | Set by             | Circumstances, with examples                                                                                               | Rules  |
| ----------------------------------------- | ------------------ | -------------------------------------------------------------------------------------------------------------------------- | ------ |
| Channels Cincinnati lists                 | Cincinnati         | listed and matched (#51) · listed, no entry matches (#52) · no longer listed (#54) · listed again (#57) · unreadable (#58) | G2, G3 |
| Allowlist entries                         | GitOps, per region | one match (#51) · two matches (#53) · entry removed (#55) · pattern matching only part of a name (#59)                     | G1, G3 |
| Other reasons a channel can't be selected | Channel controller | several at once (#60)                                                                                                      | G4     |

**Rules**

**G1. Allowlist.** Each region defines an ordered list of regular expressions in GitOps. The first expression that matches the entire channel name supplies the channel's feature gates, Z-offset, `minVersion`, required acknowledgements, `installsClosedDate` and `eolDate`.

**G2. Channel objects.** Cincinnati lists channels and releases. For nightlies, the controller uses Sippy and includes only accepted builds. The Channel controller creates a Channel object when the source lists a channel and the allowlist matches it. The controller never deletes the object.

**G3. Disabled channels.** Two conditions determine whether the controller enables a channel.

- `Listed` becomes `False` when the source stops listing the channel.
- `Allowed` becomes `False` when no allowlist entry matches it.

If either condition is `False`, the controller disables the channel, clears `.status.default` and sets `Selectable` to `False` with reason `Disabled`. Existing clusters stay on the channel. The platform blocks installs, channel changes and upgrades through it. The same alerts apply as for a channel without a default (D8).

When both conditions return to `True`, the controller enables the channel and computes its default again. If Cincinnati is unreadable, both conditions retain their previous values (D1).

**G4. Reason for blocking selection.** If several reasons apply, `Selectable` reports the first in this order.

1. `Disabled`
2. `NoDefault`
3. `InstallsClosed`

**Examples**

Unless a row specifies a different allowlist, the controller checks these entries in order.

1. `stable-4\.20`, with Z-offset 0
2. `stable-4\..*`, with Z-offset 1
3. `fast-4\..*`, which requires a feature gate

| #   | Situation                                                             | Channel object                                                                                                                   | Rules  |
| --- | --------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------- | ------ |
| 51  | Cincinnati lists stable-4.21                                          | exists and is enabled; Z-offset 1, from `stable-4\..*`                                                                           | G1, G2 |
| 52  | Cincinnati lists candidate-4.22                                       | none: no entry matches                                                                                                           | G2     |
| 53  | Cincinnati lists stable-4.20                                          | exists and is enabled; Z-offset 0, because `stable-4\.20` comes first                                                            | G1     |
| 54  | Cincinnati stops listing stable-4.19                                  | `Listed` is False, so it is disabled: no default, not selectable (`Disabled`); clusters on it stay; SRE paged if clusters use it | G3, D8 |
| 55  | GitOps drops `fast-4\..*` while Cincinnati still lists fast-4.21      | `Allowed` is False, so it is disabled                                                                                            | G3     |
| 56  | Both of the above happen to one channel                               | both conditions are False; it is disabled                                                                                        | G3     |
| 57  | Cincinnati lists stable-4.19 again                                    | `Listed` is True; it is enabled and its default is computed again                                                                | G3     |
| 58  | Cincinnati cannot be read                                             | conditions and default unchanged                                                                                                 | G3, D1 |
| 59  | The allowlist holds only `stable-4\.2`; Cincinnati lists stable-4.20  | none: a pattern must match the whole name                                                                                        | G1     |
| 60  | stable-4.19 is disabled, has no default, and its installs have closed | `Selectable` is False with reason `Disabled`                                                                                     | G4     |

### Nightly and candidate examples

n1, n2, n3 and n4 are 4.21 nightlies in build order. The day-offset is 0.

| #   | Channel and releases, oldest → newest                               | Z-offset | Default     | Rules                                        |
| --- | ------------------------------------------------------------------- | -------- | ----------- | -------------------------------------------- |
| 61  | nightly-4.21: n1, n2, n3                                            | 0        | n3          | G2, D4                                       |
| 62  | nightly-4.21: n1, n2, n3 _(CI failed)_                              | 0        | n2          | D2, D5                                       |
| 63  | nightly-4.21: n1, n2, n3 _(no CI result yet)_                       | 0        | n2          | D2: our nightly run has not finished         |
| 64  | nightly-4.21: n1, n2, n3; Sippy also reports n4, which OCP rejected | 0        | n3          | G2: only accepted nightlies are listed       |
| 65  | candidate-4.22: 4.22.0-ec.1, 4.22.0-ec.2, 4.22.0-rc.1               | 0        | 4.22.0-rc.1 | D4: version order                            |
| 66  | candidate-4.22: 4.22.0-ec.1, 4.22.0-ec.2, 4.22.0-rc.1               | 1        | 4.22.0-ec.2 | D4: the Z-offset counts listed releases here |
| 67  | nightly-4.21 while Sippy cannot be read; the default was n2         | 0        | n2 (warn)   | D1                                           |

## Part 2: Upgrade lifecycle

### Terms

- An **attempt** starts when the controller targets a cluster for an upgrade to one release (L1) and ends under L9.
- A cluster is **in flight** while an attempt is in progress.
- A **slot** is one of the `MAX_CONCURRENT_UPGRADES` upgrades a region can run at once. Each cluster in flight holds exactly one slot.
- A cluster is **healthy on a release** when it reports that release, is Available and is not Degraded.
- A **known release** has a listed image in at least one channel in the region.
- A cluster starts **waiting** when it meets all the conditions in L10 except for a free slot. It stops waiting when the attempt starts or it no longer meets those conditions.
- A cluster is **partway through an EUS upgrade** when it runs the intermediate minor after a two-minor channel change (C5).

### Controls and circumstances

| Input                                          | Set by                                                                                               | Circumstances, with examples                                                                                                                                              | Rules       |
| ---------------------------------------------- | ---------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ----------- |
| Cluster report                                 | the cluster                                                                                          | not yet healthy on the target (T2, T3) · healthy on the target (T1) · loses health and recovers (T4, T5) · healthy on a release other than the target (T15)               | L2, L3, L4  |
| `upgradeSuccessfulTimeout`, `minReadyDuration` | configuration                                                                                        | reached exactly (T2, T4)                                                                                                                                                  | L3          |
| Pin label                                      | SRE through a Zero Operator Access (ZOA) Trusted Action, or an internal account through the API (N3) | set to a newer release (T11) · set to the release the cluster ran before (T12, T13) · changed twice in one attempt (T18) · removed (T14) · names an unknown release (T19) | L6, L7, L10 |
| `.status.default`                              | Channel controller                                                                                   | advances (T8) · falls to an earlier release after an exclusion (T9, T10)                                                                                                  | L7, L10     |
| Disable upgrades                               | an internal account, through the API (N3)                                                            | set during an attempt, then a pin change (T17)                                                                                                                            | L7, L10     |
| Cluster deletion                               | customer                                                                                             | requested during an attempt (T16)                                                                                                                                         | L8          |
| Controller                                     | –                                                                                                    | stops and restarts (T6, T7)                                                                                                                                               | L2, L7      |
| Cluster health before an attempt               | the cluster                                                                                          | healthy (T8) · unhealthy (O6) · unhealthy but pinned (O7)                                                                                                                 | L11         |
| Clusters waiting for a free slot               | –                                                                                                    | pinned (O2) · partway through an EUS upgrade (O3) · others (O1) · tied (O5)                                                                                               | L12         |

### Rules

**L1. Start.** When the controller starts an attempt, it takes a free slot or keeps the slot of the attempt it replaces (L6). It records the target release and current time in `TargetedForUpgrade` and sets `.spec.release.image` to the target image.

**L2. Times.** The controller uses the timestamps in the cluster's health reports. For example, if the cluster became healthy at 30s and the controller reads that report at 50s, the soak starts at 30s (T7).

**L3. Progress.** Each attempt is in one state at a time. The table shows how the controller responds to each event. Targeted, Successful and Soaked stand for the three conditions listed under [Timelines](#timelines).

| State       | Meaning                          | Healthy on the target                                     | Loses health      | `upgradeSuccessfulTimeout` since Targeted | `minReadyDuration` of continuous health          |
| ----------- | -------------------------------- | --------------------------------------------------------- | ----------------- | ----------------------------------------- | ------------------------------------------------ |
| Upgrading   | waiting for Successful           | Enter Soaking, record Successful and start the soak clock | no change         | Enter Stuck                               | no change                                        |
| Stuck       | timed out waiting for Successful | Enter Soaking, record Successful and start the soak clock | no change         | no change                                 | no change                                        |
| Soaking     | healthy since Successful         | no change                                                 | Enter Interrupted | no change                                 | Record Soaked, end the attempt and free the slot |
| Interrupted | not healthy after Successful     | Enter Re-soaking and restart the soak clock               | no change         | no change                                 | no change                                        |
| Re-soaking  | healthy again after a loss       | no change                                                 | Enter Interrupted | no change                                 | Record Soaked, end the attempt and free the slot |

- The cluster becomes **healthy on the target** at the time it reports, or at the Targeted time if it was already healthy on that release. It **loses health** if it becomes unhealthy or stops running the target.
- The **soak clock** measures how long the cluster has stayed healthy on the target. It starts at the Successful time and restarts each time health returns.
- Both thresholds are inclusive. An event occurs at exactly `upgradeSuccessfulTimeout` or `minReadyDuration`.
- If events coincide, process them in table order from left to right. Becoming healthy on the target comes first, followed by losing health, reaching the timeout and completing the soak.

**L4. Conditions.** Each condition records a release and a time. Writing a condition replaces any previous condition of that type. The controller writes `UpgradeSuccessful` only for the target release.

A previous `UpgradeSuccessful` or `UpgradeSuccessfulSoak` remains visible until replaced. It counts for the current attempt only if it names the target release and its timestamp is at or after the attempt's Targeted time.

**L5. Metrics.** All three metrics use the cluster's channel at the start of the attempt and the target version as labels.

- `seaplane_channel_upgrades_started` counts distinct clusters ever targeted at that version in that channel. The stored count never decreases, even after controller restarts or cluster deletions.
- `seaplane_channel_upgrades_stuck` is 1 while the attempt is Stuck.
- `seaplane_channel_upgrades_soak_stuck` is 1 while the attempt is Interrupted or Re-soaking.

Both stuck metrics page SRE while they are 1. Both drop to 0 when the attempt ends.

**L6. Pins.** SRE can pin a release through a ZOA Trusted Action. Internal accounts with the required feature gate can also pin through the API (N3). If either sets or changes a pin during an attempt and the pinned release differs from the current target, the controller checks whether the release is known.

- For a known release, the controller ends the current attempt and starts a new one for the pinned release in the same slot (L1). Both stuck metrics for the old attempt drop to 0.
- For an unknown release, the attempt continues unchanged. SRE receives a warning while the pin names an unknown release. Only a ZOA Trusted Action can set such a pin because the API rejects unknown releases.

L10 applies when the cluster has no attempt in progress.

**L7. Changes during an attempt.** Removing a pin, changing `.status.default`, excluding the target, disabling upgrades or restarting the controller leaves the current attempt unchanged.

**L8. Deletion.** A request to delete the cluster ends its attempt, frees its slot and resets both stuck metrics to 0.

**L9. End.** An attempt ends only when the cluster completes its soak (L3), a pin replaces the attempt (L6) or someone requests deletion of the cluster (L8). A timeout leaves the attempt in progress.

**L10. New attempts.** A cluster with no attempt in progress starts one when it meets the health requirement (L11), receives a slot (L12) and qualifies under one of these rules.

- **With a pin**, the cluster upgrades only to the pinned release. That release must be known and different from the one the cluster runs. A pin can trigger a rollback or start an attempt even when upgrades are disabled.
- **Without a pin**, upgrades must be enabled and the channel target (C8) must be newer than the running release.

**L11. Health.** An unpinned cluster must be healthy on its running release to start an upgrade. SRE receives a warning if poor health blocks an upgrade for longer than `unhealthyUpgradeWarnAfter`. A pinned cluster can start an attempt regardless of health.

**L12. Slot allocation.** The controller assigns free slots to waiting clusters in priority order.

1. Clusters with a pin.
2. Clusters partway through an EUS upgrade.
3. All other clusters.

Within each group, the cluster that has waited longest goes first. A tie goes to the lower cluster ID.

### Timelines

These examples use `minReadyDuration` = 60s, `upgradeSuccessfulTimeout` = 45s. Assume `MAX_CONCURRENT_UPGRADES` leaves a free slot unless the row says otherwise.

**Reading the timelines**

- At time 0 the attempt starts. Before then, the cluster is healthy on 13 and has no upgrade conditions.
- Targeted(r), Successful(r) and Soaked(r) stand for `TargetedForUpgrade`, `UpgradeSuccessful` and `UpgradeSuccessfulSoak` for release r. Each cell lists the conditions on the cluster.
- **Slot** is `held` while the cluster is in flight.
- **stuck** and **soak_stuck** show the values of the two stuck metrics for this cluster (L5).
- **started** is `seaplane_channel_upgrades_started{channel="stable-4.20",version}`. Assume no other cluster has ever been targeted at that version.
- When a row covers two versions, `14:1 15:0` means the metric is 1 for 14 and 0 for 15. A single value applies to both versions.
- `–` means the controller is down and exposes no metrics.

#### T1: Upgrade completes without interruption

The cluster runs 13 and has no pin. The controller targets 14 because `.status.default` is 14.

| Time | Event                                     | Conditions                               | Slot | stuck | soak_stuck | started | Rules                       |
| ---- | ----------------------------------------- | ---------------------------------------- | ---- | ----- | ---------- | ------- | --------------------------- |
| 0s   | Targeted; `.spec.release.image` set to 14 | Targeted(14)                             | held | 0     | 0          | 1       | L1                          |
| 30s  | Healthy on 14                             | Targeted(14), Successful(14)             | held | 0     | 0          | 1       | L3: Upgrading → Soaking     |
| 90s  | Healthy for 60s since Successful(14)      | Targeted(14), Successful(14), Soaked(14) | free | 0     | 0          | 1       | L3: Soaking → Soaked        |
| 7d   | No change                                 | Targeted(14), Successful(14), Soaked(14) | free | 0     | 0          | 1       | L5: started never decreases |

#### T2: Cluster becomes Stuck at the timeout, then recovers

The initial conditions are the same as in T1.

| Time | Event             | Conditions                               | Slot | stuck | soak_stuck | started | Rules                                           |
| ---- | ----------------- | ---------------------------------------- | ---- | ----- | ---------- | ------- | ----------------------------------------------- |
| 0s   | Targeted          | Targeted(14)                             | held | 0     | 0          | 1       | L1                                              |
| 44s  | Not healthy on 14 | Targeted(14)                             | held | 0     | 0          | 1       | L3: still Upgrading                             |
| 45s  | Not healthy on 14 | Targeted(14)                             | held | 1     | 0          | 1       | L3: Upgrading → Stuck; the timeout is inclusive |
| 120s | Healthy on 14     | Targeted(14), Successful(14)             | held | 0     | 0          | 1       | L3: Stuck → Soaking                             |
| 180s | Healthy for 60s   | Targeted(14), Successful(14), Soaked(14) | free | 0     | 0          | 1       | L3: Soaking → Soaked                            |

#### T3: Stuck, never recovers

The initial conditions are the same as in T1.

| Time | Event                            | Conditions   | Slot | stuck | soak_stuck | started | Rules                                                 |
| ---- | -------------------------------- | ------------ | ---- | ----- | ---------- | ------- | ----------------------------------------------------- |
| 0s   | Targeted                         | Targeted(14) | held | 0     | 0          | 1       | L1                                                    |
| 45s  | Not healthy on 14                | Targeted(14) | held | 1     | 0          | 1       | L3: Upgrading → Stuck                                 |
| 7d   | Still not healthy; no SRE action | Targeted(14) | held | 1     | 0          | 1       | L9: only soaking, a pin, or deletion ends the attempt |

#### T4: Health lost once during soak

The initial conditions are the same as in T1.

| Time | Event                                                     | Conditions                               | Slot | stuck | soak_stuck | started | Rules                                                 |
| ---- | --------------------------------------------------------- | ---------------------------------------- | ---- | ----- | ---------- | ------- | ----------------------------------------------------- |
| 0s   | Targeted                                                  | Targeted(14)                             | held | 0     | 0          | 1       | L1                                                    |
| 30s  | Healthy on 14                                             | Targeted(14), Successful(14)             | held | 0     | 0          | 1       | L3: Upgrading → Soaking                               |
| 45s  | Loses health                                              | Targeted(14), Successful(14)             | held | 0     | 1          | 1       | L3: Soaking → Interrupted                             |
| 75s  | Healthy again                                             | Targeted(14), Successful(14)             | held | 0     | 1          | 1       | L3: Interrupted → Re-soaking; the soak clock restarts |
| 90s  | Healthy; 60s after Successful(14), but 15s since recovery | Targeted(14), Successful(14)             | held | 0     | 1          | 1       | L3: still Re-soaking                                  |
| 135s | Healthy for 60s since 75s                                 | Targeted(14), Successful(14), Soaked(14) | free | 0     | 0          | 1       | L3: Re-soaking → Soaked                               |

#### T5: Health lost twice during soak

The initial conditions are the same as in T1.

| Time | Event                                  | Conditions                               | Slot | stuck | soak_stuck | started | Rules                        |
| ---- | -------------------------------------- | ---------------------------------------- | ---- | ----- | ---------- | ------- | ---------------------------- |
| 0s   | Targeted                               | Targeted(14)                             | held | 0     | 0          | 1       | L1                           |
| 30s  | Healthy on 14                          | Targeted(14), Successful(14)             | held | 0     | 0          | 1       | L3: Upgrading → Soaking      |
| 40s  | Loses health                           | Targeted(14), Successful(14)             | held | 0     | 1          | 1       | L3: Soaking → Interrupted    |
| 50s  | Healthy again                          | Targeted(14), Successful(14)             | held | 0     | 1          | 1       | L3: Interrupted → Re-soaking |
| 100s | Loses health again, 50s after recovery | Targeted(14), Successful(14)             | held | 0     | 1          | 1       | L3: Re-soaking → Interrupted |
| 110s | Healthy again                          | Targeted(14), Successful(14)             | held | 0     | 1          | 1       | L3: Interrupted → Re-soaking |
| 170s | Healthy for 60s since 110s             | Targeted(14), Successful(14), Soaked(14) | free | 0     | 0          | 1       | L3: Re-soaking → Soaked      |

#### T6: Controller restart past the stuck timeout

As in T1, the controller targets 14. It is down from 20s to 50s.

| Time | Event                                          | Conditions                               | Slot | stuck | soak_stuck | started | Rules                            |
| ---- | ---------------------------------------------- | ---------------------------------------- | ---- | ----- | ---------- | ------- | -------------------------------- |
| 0s   | Targeted                                       | Targeted(14)                             | held | 0     | 0          | 1       | L1                               |
| 20s  | Controller stops                               | Targeted(14)                             | held | –     | –          | –       | L7                               |
| 50s  | Controller restarts; cluster not healthy on 14 | Targeted(14)                             | held | 1     | 0          | 1       | L2, L3: Upgrading → Stuck at 45s |
| 60s  | Healthy on 14                                  | Targeted(14), Successful(14)             | held | 0     | 0          | 1       | L3: Stuck → Soaking              |
| 120s | Healthy for 60s                                | Targeted(14), Successful(14), Soaked(14) | free | 0     | 0          | 1       | L3: Soaking → Soaked             |

#### T7: Cluster becomes healthy while the controller is down

The controller is down from 20s to 50s as in T6. The cluster becomes healthy on 14 at 30s.

| Time | Event                                                            | Conditions                               | Slot | stuck | soak_stuck | started | Rules                           |
| ---- | ---------------------------------------------------------------- | ---------------------------------------- | ---- | ----- | ---------- | ------- | ------------------------------- |
| 0s   | Targeted                                                         | Targeted(14)                             | held | 0     | 0          | 1       | L1                              |
| 20s  | Controller stops                                                 | Targeted(14)                             | held | –     | –          | –       | L7                              |
| 30s  | Healthy on 14, not yet seen by the controller                    | Targeted(14)                             | held | –     | –          | –       | L2                              |
| 50s  | Controller restarts; the cluster reports healthy on 14 since 30s | Targeted(14), Successful(14)             | held | 0     | 0          | 1       | L2: Successful(14) is dated 30s |
| 90s  | Healthy for 60s since 30s                                        | Targeted(14), Successful(14), Soaked(14) | free | 0     | 0          | 1       | L3: Soaking → Soaked            |

#### T8: A newer default becomes available during an upgrade

The initial conditions are the same as in T1.

| Time | Event                                      | Conditions                               | Slot | stuck | soak_stuck | started   | Rules                                |
| ---- | ------------------------------------------ | ---------------------------------------- | ---- | ----- | ---------- | --------- | ------------------------------------ |
| 0s   | Targeted                                   | Targeted(14)                             | held | 0     | 0          | 14:1 15:0 | L1                                   |
| 20s  | `.status.default` becomes 15               | Targeted(14)                             | held | 0     | 0          | 14:1 15:0 | L7                                   |
| 30s  | Healthy on 14                              | Targeted(14), Successful(14)             | held | 0     | 0          | 14:1 15:0 | L3: Upgrading → Soaking              |
| 90s  | Healthy for 60s                            | Targeted(14), Successful(14), Soaked(14) | free | 0     | 0          | 14:1 15:0 | L3: Soaking → Soaked                 |
| 100s | Next reconcile, slot free: targeted at 15  | Targeted(15), Successful(14), Soaked(14) | held | 0     | 0          | 14:1 15:1 | L10, L1                              |
| 100s | Alternative: next reconcile, region at cap | Targeted(14), Successful(14), Soaked(14) | free | 0     | 0          | 14:1 15:0 | L10: a new attempt needs a free slot |

#### T9: Target excluded in Cincinnati while in flight

The channel lists 13 and 14 with a Z-offset of 0. The cluster runs 13. The controller targets the default, 14.

| Time | Event                                                | Conditions                               | Slot | stuck | soak_stuck | started | Rules                                                      |
| ---- | ---------------------------------------------------- | ---------------------------------------- | ---- | ----- | ---------- | ------- | ---------------------------------------------------------- |
| 0s   | Targeted                                             | Targeted(14)                             | held | 0     | 0          | 1       | L1                                                         |
| 20s  | Cincinnati excludes 14; `.status.default` becomes 13 | Targeted(14)                             | held | 0     | 0          | 1       | L7: the attempt continues onto excluded 14                 |
| 30s  | Healthy on 14                                        | Targeted(14), Successful(14)             | held | 0     | 0          | 1       | L3: Upgrading → Soaking                                    |
| 90s  | Healthy for 60s                                      | Targeted(14), Successful(14), Soaked(14) | free | 0     | 0          | 1       | L3: Soaking → Soaked                                       |
| 100s | Next reconcile: running 14, default 13               | Targeted(14), Successful(14), Soaked(14) | free | 0     | 0          | 1       | L10: the default never moves a cluster to an older release |

#### T10: Target excluded while stuck

The initial conditions are the same as in T9.

| Time | Event                                                | Conditions                               | Slot | stuck | soak_stuck | started | Rules                 |
| ---- | ---------------------------------------------------- | ---------------------------------------- | ---- | ----- | ---------- | ------- | --------------------- |
| 0s   | Targeted                                             | Targeted(14)                             | held | 0     | 0          | 1       | L1                    |
| 45s  | Not healthy on 14                                    | Targeted(14)                             | held | 1     | 0          | 1       | L3: Upgrading → Stuck |
| 60s  | Cincinnati excludes 14; `.status.default` becomes 13 | Targeted(14)                             | held | 1     | 0          | 1       | L7                    |
| 300s | SRE fixes the cluster in place; healthy on 14        | Targeted(14), Successful(14)             | held | 0     | 0          | 1       | L3: Stuck → Soaking   |
| 360s | Healthy for 60s                                      | Targeted(14), Successful(14), Soaked(14) | free | 0     | 0          | 1       | L3: Soaking → Soaked  |

#### T11: SRE pins a newer patch during an upgrade

The cluster runs 13. The controller targets the default, 14, then SRE pins 15.

| Time | Event                                                | Conditions                               | Slot | stuck     | soak_stuck | started   | Rules                                                       |
| ---- | ---------------------------------------------------- | ---------------------------------------- | ---- | --------- | ---------- | --------- | ----------------------------------------------------------- |
| 0s   | Targeted                                             | Targeted(14)                             | held | 0         | 0          | 14:1 15:0 | L1                                                          |
| 45s  | Not healthy on 14                                    | Targeted(14)                             | held | 14:1 15:0 | 0          | 14:1 15:0 | L3: Upgrading → Stuck                                       |
| 60s  | SRE sets `seaplane.io/pin-version: 4.20.15`          | Targeted(15)                             | held | 0         | 0          | 14:1 15:1 | L6: a new attempt in the same slot; stuck for 14 drops to 0 |
| 104s | Not healthy on 15, 44s after the new attempt started | Targeted(15)                             | held | 0         | 0          | 14:1 15:1 | L3: still Upgrading                                         |
| 120s | Healthy on 15                                        | Targeted(15), Successful(15)             | held | 0         | 0          | 14:1 15:1 | L3: Upgrading → Soaking                                     |
| 180s | Healthy for 60s                                      | Targeted(15), Successful(15), Soaked(15) | free | 0         | 0          | 14:1 15:1 | L3: Soaking → Soaked                                        |
| 200s | Pin still set; `.status.default` still 14            | Targeted(15), Successful(15), Soaked(15) | free | 0         | 0          | 14:1 15:1 | L10: a pinned cluster follows only its pin                  |

#### T12: SRE rollback pin to the previous release during soak

The cluster upgrades from 13 to the default, 14. SRE pins 13 to roll it back.

| Time | Event                                                                | Conditions                               | Slot | stuck | soak_stuck | started   | Rules                                                                                |
| ---- | -------------------------------------------------------------------- | ---------------------------------------- | ---- | ----- | ---------- | --------- | ------------------------------------------------------------------------------------ |
| 0s   | Targeted                                                             | Targeted(14)                             | held | 0     | 0          | 13:0 14:1 | L1                                                                                   |
| 30s  | Healthy on 14                                                        | Targeted(14), Successful(14)             | held | 0     | 0          | 13:0 14:1 | L3: Upgrading → Soaking                                                              |
| 40s  | Loses health                                                         | Targeted(14), Successful(14)             | held | 0     | 13:0 14:1  | 13:0 14:1 | L3: Soaking → Interrupted                                                            |
| 60s  | SRE sets `seaplane.io/pin-version: 4.20.13`                          | Targeted(13), Successful(14)             | held | 0     | 0          | 13:1 14:1 | L6: a new attempt; soak_stuck for 14 drops to 0. L4: Successful(14) no longer counts |
| 90s  | Healthy on 13                                                        | Targeted(13), Successful(13)             | held | 0     | 0          | 13:1 14:1 | L3: Upgrading → Soaking                                                              |
| 150s | Healthy for 60s                                                      | Targeted(13), Successful(13), Soaked(13) | free | 0     | 0          | 13:1 14:1 | L3: Soaking → Soaked                                                                 |
| 200s | SRE removes the pin; next reconcile, slot free: targeted at 14 again | Targeted(14), Successful(13), Soaked(13) | held | 0     | 0          | 13:1 14:1 | L10, L1. L5: this cluster already counts for 14                                      |

#### T13: SRE pins the running release before the cluster upgrades

The controller targets the default, 14, but the cluster stays healthy on 13. SRE pins 13.

| Time | Event                                       | Conditions                               | Slot | stuck     | soak_stuck | started   | Rules                                                        |
| ---- | ------------------------------------------- | ---------------------------------------- | ---- | --------- | ---------- | --------- | ------------------------------------------------------------ |
| 0s   | Targeted                                    | Targeted(14)                             | held | 0         | 0          | 13:0 14:1 | L1                                                           |
| 45s  | Still running 13; not healthy on 14         | Targeted(14)                             | held | 13:0 14:1 | 0          | 13:0 14:1 | L3: Upgrading → Stuck                                        |
| 60s  | SRE sets `seaplane.io/pin-version: 4.20.13` | Targeted(13), Successful(13)             | held | 0         | 0          | 13:1 14:1 | L6. L3: Successful(13) is dated 60s, the new attempt's start |
| 120s | Healthy on 13 for 60s since 60s             | Targeted(13), Successful(13), Soaked(13) | free | 0         | 0          | 13:1 14:1 | L3: Soaking → Soaked                                         |

#### T14: Pin removed while in flight

The cluster runs 13 and the default is 14. The label `seaplane.io/pin-version: 4.20.15` sets the target to 15.

| Time | Event                                        | Conditions                               | Slot | stuck | soak_stuck | started | Rules                                        |
| ---- | -------------------------------------------- | ---------------------------------------- | ---- | ----- | ---------- | ------- | -------------------------------------------- |
| 0s   | Targeted by the pin                          | Targeted(15)                             | held | 0     | 0          | 1       | L1                                           |
| 20s  | SRE removes the pin; `.status.default` is 14 | Targeted(15)                             | held | 0     | 0          | 1       | L7: the attempt to 15 continues              |
| 30s  | Healthy on 15                                | Targeted(15), Successful(15)             | held | 0     | 0          | 1       | L3: Upgrading → Soaking                      |
| 90s  | Healthy for 60s                              | Targeted(15), Successful(15), Soaked(15) | free | 0     | 0          | 1       | L3: Soaking → Soaked                         |
| 100s | Next reconcile: running 15, default 14       | Targeted(15), Successful(15), Soaked(15) | free | 0     | 0          | 1       | L10: stays on 15 until the default passes it |

#### T15: Healthy on a release other than the target

The controller targets the default, 14, but the cluster stays healthy on 13.

| Time | Event               | Conditions   | Slot | stuck | soak_stuck | started | Rules                                         |
| ---- | ------------------- | ------------ | ---- | ----- | ---------- | ------- | --------------------------------------------- |
| 0s   | Targeted            | Targeted(14) | held | 0     | 0          | 1       | L1                                            |
| 30s  | Healthy on 13       | Targeted(14) | held | 0     | 0          | 1       | L4: Successful is written only for the target |
| 45s  | Still healthy on 13 | Targeted(14) | held | 1     | 0          | 1       | L3: Upgrading → Stuck                         |

#### T16: Cluster deleted while in flight

The controller targets the default, 14, for a cluster running 13. The customer requests deletion while the upgrade is Stuck.

| Time | Event                                                           | Conditions   | Slot | stuck | soak_stuck | started | Rules                                        |
| ---- | --------------------------------------------------------------- | ------------ | ---- | ----- | ---------- | ------- | -------------------------------------------- |
| 0s   | Targeted                                                        | Targeted(14) | held | 0     | 0          | 1       | L1                                           |
| 45s  | Not healthy on 14                                               | Targeted(14) | held | 1     | 0          | 1       | L3: Upgrading → Stuck                        |
| 60s  | Deletion requested; the Cluster still exists while cleanup runs | Targeted(14) | free | 0     | 0          | 1       | L8                                           |
| 120s | Cluster gone                                                    | –            | free | 0     | 0          | 1       | L5: started still counts the deleted cluster |
| 150s | Controller restarts                                             | –            | free | 0     | 0          | 1       | L5: started is stored                        |

#### T17: Upgrades disabled while in flight, then a pin

The cluster starts as in T1. An internal account then disables upgrades through the API.

| Time | Event                                                               | Conditions                               | Slot | stuck | soak_stuck | started   | Rules                                                                  |
| ---- | ------------------------------------------------------------------- | ---------------------------------------- | ---- | ----- | ---------- | --------- | ---------------------------------------------------------------------- |
| 0s   | Targeted                                                            | Targeted(14)                             | held | 0     | 0          | 14:1 15:0 | L1                                                                     |
| 20s  | Upgrades disabled for the cluster                                   | Targeted(14)                             | held | 0     | 0          | 14:1 15:0 | L7: the attempt continues                                              |
| 30s  | Healthy on 14                                                       | Targeted(14), Successful(14)             | held | 0     | 0          | 14:1 15:0 | L3: Upgrading → Soaking                                                |
| 90s  | Healthy for 60s                                                     | Targeted(14), Successful(14), Soaked(14) | free | 0     | 0          | 14:1 15:0 | L3: Soaking → Soaked                                                   |
| 100s | `.status.default` becomes 15                                        | Targeted(14), Successful(14), Soaked(14) | free | 0     | 0          | 14:1 15:0 | L10: no attempt towards the channel target while upgrades are disabled |
| 120s | The account sets `seaplane.io/pin-version: 4.20.15` through the API | Targeted(15), Successful(14), Soaked(14) | held | 0     | 0          | 14:1 15:1 | L10: a pin-driven attempt still starts; N3                             |

#### T18: The same release targeted twice

The cluster upgrades from 13 to the default, 14. During the soak, SRE pins 13, then changes the pin to 14 before the rollback starts.

| Time | Event                                                      | Conditions                               | Slot | stuck | soak_stuck | started   | Rules                                                                                                                       |
| ---- | ---------------------------------------------------------- | ---------------------------------------- | ---- | ----- | ---------- | --------- | --------------------------------------------------------------------------------------------------------------------------- |
| 0s   | Targeted                                                   | Targeted(14)                             | held | 0     | 0          | 13:0 14:1 | L1                                                                                                                          |
| 30s  | Healthy on 14                                              | Targeted(14), Successful(14)             | held | 0     | 0          | 13:0 14:1 | L3: Upgrading → Soaking                                                                                                     |
| 40s  | SRE pins 13                                                | Targeted(13), Successful(14)             | held | 0     | 0          | 13:1 14:1 | L6                                                                                                                          |
| 45s  | SRE changes the pin to 14; still healthy on 14             | Targeted(14), Successful(14)             | held | 0     | 0          | 13:1 14:1 | L6. L4: the Successful(14) of 30s does not count, so a new one is written, dated 45s. L5: the cluster already counts for 14 |
| 90s  | Healthy on 14 since 30s; 45s since the new attempt started | Targeted(14), Successful(14)             | held | 0     | 0          | 13:1 14:1 | L3: still Soaking                                                                                                           |
| 105s | Healthy for 60s since 45s                                  | Targeted(14), Successful(14), Soaked(14) | free | 0     | 0          | 13:1 14:1 | L3: Soaking → Soaked                                                                                                        |

#### T19: Pin names an unknown release

The cluster starts as in T1. SRE pins 4.20.99, which no channel lists.

| Time | Event                                       | Conditions                               | Slot | stuck | soak_stuck | started | Rules                                                  |
| ---- | ------------------------------------------- | ---------------------------------------- | ---- | ----- | ---------- | ------- | ------------------------------------------------------ |
| 0s   | Targeted                                    | Targeted(14)                             | held | 0     | 0          | 1       | L1                                                     |
| 20s  | SRE sets `seaplane.io/pin-version: 4.20.99` | Targeted(14)                             | held | 0     | 0          | 1       | L6: unknown release, so nothing changes; SRE is warned |
| 30s  | Healthy on 14                               | Targeted(14), Successful(14)             | held | 0     | 0          | 1       | L3: Upgrading → Soaking                                |
| 90s  | Healthy for 60s                             | Targeted(14), Successful(14), Soaked(14) | free | 0     | 0          | 1       | L3: Soaking → Soaked                                   |
| 100s | Pin still names 4.20.99                     | Targeted(14), Successful(14), Soaked(14) | free | 0     | 0          | 1       | L10: no new attempt; the warning continues (L6)        |

### Slot order examples

Each row assumes one free slot and `unhealthyUpgradeWarnAfter` = 7 days. Cluster IDs sort as a < b < c < d < e.

| #   | Waiting clusters, with time waited                                       | Gets the slot                                   | Rules                           |
| --- | ------------------------------------------------------------------------ | ----------------------------------------------- | ------------------------------- |
| O1  | a (3h), b (1h)                                                           | a                                               | L12: longest waiting first      |
| O2  | a (3h), b (1h, pinned)                                                   | b                                               | L12: pins first                 |
| O3  | a (3h), c (1h, EUS walk in progress)                                     | c                                               | L12: EUS walks before the rest  |
| O4  | b (1h, pinned), c (5h, EUS walk in progress)                             | b                                               | L12: pins before EUS walks      |
| O5  | a (2h), d (2h)                                                           | a                                               | L12: a tie goes to the lower ID |
| O6  | a (3h); e is behind its channel target but has been unhealthy for 9 days | a; e is not waiting, and SRE is warned about it | L11                             |
| O7  | a (3h), e (1h, pinned, unhealthy)                                        | e                                               | L11: a pin needs no health; L12 |

## Part 3: Installs, channel changes and end of life

At install, the customer selects a channel. Later, the customer can request a change, SRE can override the channel or the end-of-life (EOL) controller can move the cluster off a retiring channel. In each case the destination must be selectable. Changing the channel sets the target for a subsequent upgrade (Part 2). The examples in this part use full version numbers.

### Terms

- The **running minor** is the minor version of the release the cluster runs.
- The **distance** is the destination channel's minor minus the running minor. It is undefined when the major versions differ.
- The **intermediate channel** is the stable channel between two minors in a two-step EUS upgrade. For `eus-4.20` to `eus-4.22`, it is `stable-4.21`.
- A **retiring channel** has an `eolDate`.
- The **next channel** is in the same group as the retiring channel, one minor ahead or two for EUS. For example, `stable-4.20` moves to `stable-4.21` and `eus-4.20` moves to `eus-4.22`.

### Controls and circumstances

| Input                      | Set by                                        | Circumstances, with examples                                                                                                                                                       | Rules          |
| -------------------------- | --------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | -------------- |
| Install request            | customer, or an internal account              | channel only (A1) · no channel (A2) · raw image (A3–A5) · pin at creation (A6, A7) · raw image and pin (A8) · disable upgrades (A10)                                               | N1–N4          |
| Changes after install      | customer, or an internal account              | pin changed through the API (A12) · pin attempted by a customer account (A13) · unknown pin (A14) · upgrades disabled later (T17)                                                  | N3             |
| Target channel             | customer, SRE override, or EOL channel change | same channel (M1) · same minor (M2) · next minor (M4) · two minors to EUS (M12) · two minors to non-EUS (M11) · lower minor (M16) · more than two minors (M17) · other major (M18) | C2, C3         |
| Target channel state       | Channel controller, GitOps                    | selectable (M4) · no Default Z (M3) · feature gate missing (M9) · installs closed (M10)                                                                                            | C1             |
| Intermediate channel state | Channel controller, GitOps                    | has a Default Z (M12) · no Default Z (M13) · installs closed (M15)                                                                                                                 | C5             |
| Acknowledgements           | customer                                      | all given (M4) · one missing (M5) · skipped by an SRE override or an EOL channel change (M20, F1)                                                                                  | C4, C5, C9, E5 |
| Node pool versions         | customer                                      | within two minors (M4) · three minors behind (M6, M14) · no version reported (M7) · no node pools (M8) · not checked at an EOL channel change (F8)                                 | C6, E5, E6     |
| Upgrade in flight          | Part 2                                        | yes (M19, F4)                                                                                                                                                                      | C7, E5         |
| `installsClosedDate`       | GitOps                                        | passed (T21)                                                                                                                                                                       | E1, E2         |
| `eolDate`                  | GitOps                                        | set (T21) · passed (F11)                                                                                                                                                           | E3–E7          |
| Customer notice            | notification service                          | delivered on time (T21) · delivered late (T22) · not delivered (F9)                                                                                                                | E3, E4, E7     |
| Pin                        | SRE                                           | set on a cluster on a retiring channel (T23, F5)                                                                                                                                   | E2, E5, E7     |

### Rules

**N1. Channel required.** Every install request must name a channel that the account can select (C1), even when an internal control supplies the release.

**N2. Release.** The cluster installs the channel's Default Z unless an internal control (N3) supplies the release.

**N3. Internal controls.** Each control has its own API field and feature gate. Only internal, non-production AWS accounts can receive these gates. The API rejects a request that uses a control without the corresponding gate. For customer accounts, SRE can set a pin through a ZOA Trusted Action.

- **Raw image.** At install, the cluster uses the supplied image without validation. After install, it follows the usual upgrade rules for its channel.
- **Pin.** At install, the cluster uses the pinned release. After install, setting, changing or removing a pin has the same effect as an SRE pin (L6, L7, L10). The API rejects unknown releases.
- **Disable upgrades.** An internal account can disable automatic upgrades at install or later. A pin can still start an attempt (L10).

**N4. One release source.** The API rejects an install request that supplies both a raw image and a pin.

**C1. Selectable destination.** A cluster can change to a channel only if the channel exists, is enabled (G3) and has a Default Z (D8). The account must have all the channel's required feature gates. The channel must still be open to new installs (E1).

**C2. Same channel.** A request to set the current channel leaves the cluster unchanged.

**C3. Distance.** Compare the destination minor with the running minor.

- For the same minor, accept the change without further checks.
- For the next minor, apply C4.
- For a destination two minors ahead, require an EUS channel and apply C5.
- Reject any earlier minor, different major, non-EUS destination two minors ahead or destination more than two minors ahead.

**C4. Next minor.** The customer must provide all acknowledgements required by the destination channel. The cluster must pass the node pool version skew check (C6) for the destination minor.

**C5. Two-step EUS upgrade.** The intermediate channel must have a Default Z. It can be closed to new installs because the customer selects only the destination channel. Check both the intermediate and destination minor versions for required customer acknowledgements and node pool version skew (C6).

**C6. Version skew.** The check fails if any node pool reports no version, runs a different major version or would be three or more minors behind the control plane. A cluster with no node pools passes.

**C7. Upgrades in progress.** A customer or SRE can change the channel during an upgrade. The current attempt keeps its target (L7). The new channel applies to the next attempt. An EOL channel change waits for the current attempt to end (E5).

**C8. Channel target.** The Upgrade controller uses the distance to the cluster's selected channel to determine the target for the next attempt (L10).

- At distance 0 or 1, use the selected channel's Default Z.
- At distance 2 with an EUS destination, use the intermediate channel's Default Z. Once the cluster runs the intermediate minor, the distance is 1.
- In all other cases, there is no channel target.

For alerts under D8, count a cluster that needs the intermediate channel as using that channel.

**C9. Who can change the channel.** Customer requests through the API must pass C1–C6. SRE can use the channel override ZOA Trusted Action to skip the acknowledgements. All other checks still apply to that override. The EOL controller follows E5.

**E1. Install closure.** Starting on `installsClosedDate`, the channel's `Selectable` condition is `False` with reason `InstallsClosed` unless another reason takes precedence (G4). The API rejects new installs and requests to switch to the channel. The Channel controller still computes the Default Z and clusters already on the channel keep upgrading.

**E2. Pin alerts.** Each pinned cluster raises a warning for SRE. The warning becomes a page as soon as the channel has an `installsClosedDate` or an `eolDate`, even if that date is in the future.

**E3. Notice.** GitOps sets the minimum notice period (`eolNoticeLeadTime`) and how far before EOL to schedule the channel change (`eolFlipMargin`).

Starting at `eolDate − eolFlipMargin − eolNoticeLeadTime`, the notification service sends the customer one notice per cluster on the retiring channel. The notice gives the scheduled time of the channel change. The service retries failed deliveries until each notice arrives.

**E4. Scheduled time.** A cluster has no scheduled time until the customer receives the notice. The earliest time the controller can change the channel is the later of two times.

- `eolDate − eolFlipMargin`
- The time the customer received the notice plus `eolNoticeLeadTime`

**E5. EOL channel change.** At or after the scheduled time, the EOL controller moves a cluster from the retiring channel to the next channel when all of these conditions hold.

- The cluster has no pin and no upgrade in progress.
- The retiring channel has a Default Z and the cluster runs that release or a newer one.
- The next channel is selectable (C1) and within the allowed version range (C3).
- For a two-step EUS upgrade, the intermediate channel has a Default Z (C5).

The EOL controller skips the administrator acknowledgement and node pool version skew checks in C4 and C5. It updates `.spec.channel`. The Upgrade controller then upgrades the cluster to the channel target (C8) under the rules in Part 2.

**E6. Pins, release checks and node pools.** Pins, release exclusions and CI requirements still apply at EOL. If any requirement blocks the change, the cluster stays on the retiring channel even after `eolDate`.

Customers upgrade their own node pools. The notice (E3) gives them time to upgrade before the channel changes. The EOL controller proceeds even if the node pools would be three or more minors behind the new control plane. The platform never changes node pool versions.

**E7. Escalation.** SRE receives a page for each cluster still on the retiring channel while any of these conditions holds.

- The scheduled time falls after `eolDate`.
- The notice is still undelivered after `eolDate − eolNoticeLeadTime`.
- At or after the scheduled time, the cluster is pinned, the retiring channel has no Default Z or the destination fails a required check.
- The cluster remains on the channel at or after `eolDate`.

Before `eolDate`, an upgrade in progress or a wait to reach the retiring channel's Default Z does not by itself trigger a page.

### Install examples

Unless a row says otherwise, the account has no internal feature gates and can select `stable-4.20`, whose Default Z is `4.20.15`.

| #   | Request                                                                                               | Result                                                                | Rules       |
| --- | ----------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------- | ----------- |
| A1  | channel stable-4.20                                                                                   | installs 4.20.15                                                      | N1, N2      |
| A2  | no channel                                                                                            | rejected                                                              | N1          |
| A3  | channel stable-4.20 and a raw image; the account has the raw-image gate                               | installs the raw image                                                | N1, N3      |
| A4  | a raw image and no channel; the account has the raw-image gate                                        | rejected                                                              | N1          |
| A5  | channel stable-4.20 and a raw image                                                                   | rejected: no raw-image gate                                           | N3          |
| A6  | channel stable-4.20 and pin 4.20.13; the account has the pin gate                                     | installs 4.20.13 with the pin label                                   | N3          |
| A7  | channel stable-4.20 and pin 4.20.99; the account has the pin gate                                     | rejected: unknown release                                             | N3          |
| A8  | channel stable-4.20, a raw image and a pin; the account has both gates                                | rejected                                                              | N4          |
| A9  | channel stable-4.20 and a raw image; stable-4.20 has no Default Z; the account has the raw-image gate | rejected: the channel is not selectable                               | N1, C1, D8  |
| A10 | channel stable-4.20 with upgrades disabled; the account has that gate                                 | installs 4.20.15 and is never upgraded automatically                  | N2, N3, L10 |
| A11 | channel fast-4.21, which requires a feature gate the account lacks                                    | rejected                                                              | N1, C1      |
| A12 | after install, the account changes the pin to 4.20.15 through the API; it has the pin gate            | the cluster is upgraded to 4.20.15                                    | N3, L6, L10 |
| A13 | after install, a customer account tries to set the pin through the API                                | rejected: no pin gate. Only SRE can pin the cluster, through a ZOA TA | N3          |
| A14 | after install, the account pins 4.20.99 through the API; it has the pin gate                          | rejected: unknown release                                             | N3          |

### Channel change examples

Unless a row says otherwise, the cluster runs `4.20.13` and all node pools run `4.20`. Every channel exists, is selectable and has a Default Z. The request includes every required acknowledgement.

| #   | Running | From        | To          | Situation                                           | Result                                          | Rules                                               |
| --- | ------- | ----------- | ----------- | --------------------------------------------------- | ----------------------------------------------- | --------------------------------------------------- |
| M1  | 4.20.13 | stable-4.20 | stable-4.20 | –                                                   | no change                                       | C2                                                  |
| M2  | 4.20.13 | stable-4.20 | fast-4.20   | no acknowledgements given                           | accepted                                        | C3: same minor, no further checks                   |
| M3  | 4.20.13 | stable-4.20 | fast-4.20   | fast-4.20 has no Default Z                          | rejected                                        | C1, D8                                              |
| M4  | 4.20.13 | stable-4.20 | stable-4.21 | –                                                   | accepted                                        | C4                                                  |
| M5  | 4.20.13 | stable-4.20 | stable-4.21 | a required acknowledgement is missing               | rejected                                        | C4                                                  |
| M6  | 4.20.13 | stable-4.20 | stable-4.21 | a node pool runs 4.18                               | rejected                                        | C6: three minors below 4.21                         |
| M7  | 4.20.13 | stable-4.20 | stable-4.21 | a node pool reports no version                      | rejected                                        | C6                                                  |
| M8  | 4.20.13 | stable-4.20 | stable-4.21 | no node pools                                       | accepted                                        | C6                                                  |
| M9  | 4.20.13 | stable-4.20 | stable-4.21 | the account lacks the channel's feature gate        | rejected                                        | C1                                                  |
| M10 | 4.20.13 | stable-4.20 | stable-4.21 | stable-4.21's installs have closed                  | rejected                                        | C1, E1                                              |
| M11 | 4.20.13 | stable-4.20 | stable-4.22 | –                                                   | rejected                                        | C3: two minors to a non-EUS channel                 |
| M12 | 4.20.13 | eus-4.20    | eus-4.22    | –                                                   | accepted                                        | C5                                                  |
| M13 | 4.20.13 | eus-4.20    | eus-4.22    | stable-4.21 has no Default Z                        | rejected                                        | C5                                                  |
| M14 | 4.20.13 | eus-4.20    | eus-4.22    | a node pool runs 4.19                               | rejected                                        | C6: fine for 4.21, three minors below 4.22          |
| M15 | 4.20.13 | eus-4.20    | eus-4.22    | stable-4.21's installs have closed                  | accepted                                        | C5: the intermediate channel need not be selectable |
| M16 | 4.21.3  | stable-4.21 | stable-4.20 | –                                                   | rejected                                        | C3: lower minor                                     |
| M17 | 4.20.13 | eus-4.20    | eus-4.24    | –                                                   | rejected                                        | C3: more than two minors                            |
| M18 | 4.20.13 | stable-4.20 | stable-5.0  | –                                                   | rejected                                        | C3: different major                                 |
| M19 | 4.20.13 | stable-4.20 | stable-4.21 | an upgrade to 4.20.14 is in flight                  | accepted; the upgrade to 4.20.14 finishes first | C7                                                  |
| M20 | 4.20.13 | stable-4.20 | stable-4.21 | SRE override; a required acknowledgement is missing | accepted                                        | C9                                                  |
| M21 | 4.20.13 | stable-4.20 | stable-4.21 | SRE override; a node pool runs 4.18                 | rejected                                        | C9, C6                                              |

#### T20: Two-step EUS upgrade after M12

The Default Z is `4.21.7` for `stable-4.21` and `4.22.1` for `eus-4.22`. Times are illustrative.

| Time | Event                   | Channel target           | Running | Slot | Rules                         |
| ---- | ----------------------- | ------------------------ | ------- | ---- | ----------------------------- |
| 0    | Channel set to eus-4.22 | 4.21.7, from stable-4.21 | 4.20.13 | free | C5, C8                        |
| 0    | Targeted at 4.21.7      | 4.21.7, from stable-4.21 | 4.20.13 | held | L10, L1                       |
| 1h   | Soaked on 4.21.7        | 4.22.1, from eus-4.22    | 4.21.7  | free | L3; C8: the distance is now 1 |
| 1h   | Targeted at 4.22.1      | 4.22.1, from eus-4.22    | 4.21.7  | held | L10, L1                       |
| 2h   | Soaked on 4.22.1        | 4.22.1, from eus-4.22    | 4.22.1  | free | L3                            |

### End of life examples

In these examples, D is `eolDate`, `eolNoticeLeadTime` is 30 days and `eolFlipMargin` is 10 days.

Unless a row says otherwise, the cluster uses `stable-4.20` with a Default Z of `4.20.15`. The next channel is `stable-4.21` with a Default Z of `4.21.7`. The retiring channel closes to new installs (`installsClosedDate`) at D − 60d. Node pools run `4.20`.

#### Flip decisions

The test tables call the EOL channel change a “flip” (E5). Unless a row says otherwise, assess the cluster at the scheduled time. Assume the customer received the notice and the cluster is unpinned with no upgrade in progress.

| #   | Situation                                                                                    | Outcome                                        | SRE  | Rules                                             |
| --- | -------------------------------------------------------------------------------------------- | ---------------------------------------------- | ---- | ------------------------------------------------- |
| F1  | runs 4.20.15                                                                                 | moved to stable-4.21                           | –    | E5                                                |
| F2  | runs 4.20.16; 4.20.16 was excluded after the cluster reached it, so the Default Z is 4.20.15 | moved to stable-4.21                           | –    | E5: newer than the dying Default Z                |
| F3  | runs 4.20.13 and waits for a free slot                                                       | stays until it reaches 4.20.15, then moves     | –    | E5, E7                                            |
| F4  | an upgrade to 4.20.15 is in flight                                                           | stays until it soaks, then moves               | –    | E5, E7                                            |
| F5  | pinned to 4.20.13                                                                            | stays                                          | page | E5, E6, E7                                        |
| F6  | every remaining Z in stable-4.20 is excluded, so it has no Default Z                         | stays                                          | page | E5, E6, E7                                        |
| F7  | stable-4.21 has no Default Z                                                                 | stays                                          | page | C1, E7                                            |
| F8  | a node pool runs 4.18                                                                        | moved to stable-4.21                           | –    | E5, E6: the skew check is not applied at the flip |
| F9  | the notice is still undelivered and D − 30d has passed                                       | no flip time; stays                            | page | E4, E7                                            |
| F10 | eus-4.20 is dying; the cluster runs its Default Z; stable-4.21 has a Default Z               | moved to eus-4.22, walking through stable-4.21 | –    | E5, C5, C8                                        |
| F11 | D has passed, and the cluster is still on stable-4.20 for any reason                         | stays                                          | page | E6, E7                                            |
| F12 | the customer already moved the cluster to stable-4.21                                        | nothing happens; it is not on a dying channel  | –    | E5                                                |

#### T21: Normal migration

| Time    | Event                                     | `.spec.channel` | Running | Notice                     | SRE | Rules                                                                |
| ------- | ----------------------------------------- | --------------- | ------- | -------------------------- | --- | -------------------------------------------------------------------- |
| D − 60d | `installsClosedDate` passes               | stable-4.20     | 4.20.13 | –                          | –   | E1: stable-4.20 is no longer selectable; the cluster keeps upgrading |
| D − 50d | Upgraded to the dying channel's Default Z | stable-4.20     | 4.20.15 | –                          | –   | L10                                                                  |
| D − 40d | Notice delivered                          | stable-4.20     | 4.20.15 | delivered; flip at D − 10d | –   | E3, E4                                                               |
| D − 10d | Flip                                      | stable-4.21     | 4.20.15 | delivered                  | –   | E5                                                                   |
| D − 10d | Targeted at 4.21.7                        | stable-4.21     | 4.20.15 | delivered                  | –   | C8, L10                                                              |
| D − 9d  | Soaked on 4.21.7                          | stable-4.21     | 4.21.7  | delivered                  | –   | L3                                                                   |

#### T22: Late notice

The cluster starts as in T21. The notification service is unavailable until D − 20d.

| Time    | Event                             | `.spec.channel` | Running | Notice    | SRE  | Rules                                    |
| ------- | --------------------------------- | --------------- | ------- | --------- | ---- | ---------------------------------------- |
| D − 40d | Notice cannot be delivered        | stable-4.20     | 4.20.15 | retrying  | –    | E3                                       |
| D − 30d | Still undelivered                 | stable-4.20     | 4.20.15 | retrying  | page | E7: no flip time, and D − 30d has passed |
| D − 20d | Notice delivered; flip at D + 10d | stable-4.20     | 4.20.15 | delivered | page | E4; E7: the flip time is after D         |
| D + 10d | Flip                              | stable-4.21     | 4.20.15 | delivered | –    | E5                                       |

#### T23: Pinned cluster

The cluster starts as in T21 with a pin to 4.20.13.

| Time    | Event                                    | `.spec.channel` | Running | Notice                     | SRE  | Rules                                                        |
| ------- | ---------------------------------------- | --------------- | ------- | -------------------------- | ---- | ------------------------------------------------------------ |
| D − 60d | `installsClosedDate` passes              | stable-4.20     | 4.20.13 | –                          | page | E2: the pin alert now pages                                  |
| D − 40d | Notice delivered                         | stable-4.20     | 4.20.13 | delivered; flip at D − 10d | page | E3, E2                                                       |
| D − 10d | Flip time; pinned, so not moved          | stable-4.20     | 4.20.13 | delivered                  | page | E5, E7                                                       |
| D − 5d  | SRE removes the pin; targeted at 4.20.15 | stable-4.20     | 4.20.13 | delivered                  | –    | L10; E7: upgrading towards the dying Default Z does not page |
| D − 4d  | Soaked on 4.20.15; flipped               | stable-4.21     | 4.20.15 | delivered                  | –    | E5                                                           |

## Part 4: CI results

The Channel controller uses the CI result for a release image to decide whether that release can become the Default Z (D2, D7).

### Controls and circumstances

| Input                                   | Set by       | Circumstances, with examples                                                         | Rules |
| --------------------------------------- | ------------ | ------------------------------------------------------------------------------------ | ----- |
| Releases running or pinned in the fleet | every region | on the target's minor (X1) · on the minor below (X3) · added after a run starts (X4) | V1    |
| Test cadence                            | CI           | nightly (X1) · candidate (X2) · candidate that is a Y+1 target (X3)                  | V1    |
| Pairing results in one run              | CI           | all passed (R1) · one failed (R8) · some still running (R7)                          | V2    |
| Runs over time                          | CI           | pending (R2) · a newer pass or fail (R3–R5) · old (R6)                               | V3    |

### Rules

**V1. Test matrix.** Each run tests one target release image. At the start of the run, CI identifies every release on the target minor that a cluster runs or has pinned in any region. It excludes the target itself. For a candidate for the next minor (Y+1), CI also includes releases running or pinned on the preceding minor. Nightly runs cover only the target minor.

For each source release, CI installs the source, upgrades it to the target and runs the end-to-end tests. CI also tests a fresh install of the target.

**V2. Run result.** A run fails as soon as any source and target pair fails. It passes when every pair has passed. Until then it is pending. A failed nightly run triggers a revert request to OCP.

**V3. Image result.** The most recent completed run determines the CI result for the release image. A new pass replaces an older failure and a new failure replaces an older pass. Pending runs leave the result unchanged. Results never expire. If no run has finished, the image has no result and does not meet D2.

### Examples

The fleet across all regions runs 4.20.13, 4.21.3 and 4.21.5, and one cluster is pinned to 4.21.1.

| #   | Run                                                             | Sources                                                                    | Rules                                                            |
| --- | --------------------------------------------------------------- | -------------------------------------------------------------------------- | ---------------------------------------------------------------- |
| X1  | nightly for 4.21                                                | 4.21.1, 4.21.3, 4.21.5                                                     | V1                                                               |
| X2  | candidate 4.21.6                                                | 4.21.1, 4.21.3, 4.21.5                                                     | V1                                                               |
| X3  | candidate 4.22.0-rc.1, a Y+1 target                             | 4.21.1, 4.21.3, 4.21.5                                                     | V1: no fleet release is on 4.22 yet; 4.20.13 is two minors below |
| X4  | candidate 4.21.6; a cluster reaches 4.21.4 after the run starts | 4.21.1, 4.21.3, 4.21.5. The run's result stands; 4.21.4 joins the next run | V1, V3                                                           |

| #   | Runs for the payload, oldest → newest              | CI result                                           | Rules                                       |
| --- | -------------------------------------------------- | --------------------------------------------------- | ------------------------------------------- |
| R1  | passed                                             | passed                                              | V3                                          |
| R2  | pending                                            | none, which is not a pass                           | V2, V3                                      |
| R3  | passed, then pending                               | passed                                              | V3: a pending run changes nothing           |
| R4  | passed, then failed                                | failed                                              | V3: the newer result replaces the older one |
| R5  | failed, then passed                                | passed                                              | V3                                          |
| R6  | passed 90 days ago, nothing since                  | passed                                              | V3: results never expire                    |
| R7  | one run: 11 of 12 pairings passed, 1 still running | the run is pending; the payload result is unchanged | V2                                          |
| R8  | one run: 1 pairing failed, 3 still running         | the run has failed                                  | V2                                          |

## Part 5: Invariants

Randomized fleet simulations check that these rules hold at all times.

| #   | Invariant                                                                                                                                                                                                 | Follows from |
| --- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------ |
| I1  | The number of clusters in flight in a region never exceeds `MAX_CONCURRENT_UPGRADES`.                                                                                                                     | L1, L6, L10  |
| I2  | A cluster holds a slot exactly while it is in flight, and never more than one.                                                                                                                            | L1, L9       |
| I3  | No timeout frees a slot. Only soaking, a pin, or a deletion request ends an attempt.                                                                                                                      | L9           |
| I4  | Only a pin set or changed by SRE or an internal account with the required feature gate can replace an upgrade target during an attempt.                                                                   | L6, L7, N3   |
| I5  | Without a pin, a cluster is never targeted at a release older than the one it runs.                                                                                                                       | L10          |
| I6  | The stuck and soak-stuck metrics are never both 1 for the same attempt.                                                                                                                                   | L3, L5       |
| I7  | `seaplane_channel_upgrades_started` never decreases.                                                                                                                                                      | L5           |
| I8  | A controller restart changes no state, condition or metric value.                                                                                                                                         | L2, L5, L7   |
| I9  | The default depends only on the current inputs, except that it keeps its value while a source cannot be read.                                                                                             | D1, D9       |
| I10 | The default is never an excluded release.                                                                                                                                                                 | D2, D7       |
| I11 | The default never has a failed CI result, and it lacks a CI pass only when it is the floor release.                                                                                                       | D2, D7       |
| I12 | When `minVersion` is set, the default is at or above it, or SRE is paged.                                                                                                                                 | D6, D7       |
| I13 | Without `minVersion`, the default is never above the upper bound (D4).                                                                                                                                    | D5, D6       |
| I14 | Without `minVersion`, the default always meets the region's minimum age requirement.                                                                                                                      | D5, D6       |
| I15 | With the same inputs apart from the day-offset, a region with a larger day-offset never has a newer default.                                                                                              | D3, D5, D7   |
| I16 | The SLO breach alert never changes the default.                                                                                                                                                           | D9           |
| I17 | A channel without a default is never selectable.                                                                                                                                                          | D8           |
| I18 | A channel change never lowers a cluster's minor or changes its major.                                                                                                                                     | C3           |
| I19 | A customer or SRE request to move to a later minor must pass the node pool version skew check for the destination and any intermediate minor. Same-minor changes and EOL channel changes skip this check. | C3–C6, E5    |
| I20 | An EOL channel change respects pins, release exclusions and CI requirements.                                                                                                                              | E5, E6       |
| I21 | The controller waits at least `eolNoticeLeadTime` after the customer receives notice before changing the channel at EOL.                                                                                  | E3, E4, E5   |
| I22 | From `eolDate`, SRE receives a page for every cluster still on the retiring channel.                                                                                                                      | E7           |
| I23 | A disabled channel never has a default and is never selectable.                                                                                                                                           | G3           |
| I24 | Every cluster is installed on a channel that was selectable at the time.                                                                                                                                  | N1           |
| I25 | Without a pin, an unhealthy cluster never starts an attempt.                                                                                                                                              | L11          |
| I26 | Waiting pinned clusters get free slots before unpinned clusters.                                                                                                                                          | L12          |
| I27 | The most recent completed run determines the CI result for a release image.                                                                                                                               | V3           |
| I28 | A cluster with upgrades disabled is never upgraded except through its pin.                                                                                                                                | L10, N3      |
| I29 | The platform leaves node pool versions unchanged during upgrades and EOL channel changes.                                                                                                                 | E6           |
