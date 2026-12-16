# Cluster Upgrades: Rules and Examples

This document makes these parts of [ROSA V2 Cluster Upgrades](cluster-upgrades.md) precise:

- **Part 1:** which channels exist, and how the Channel controller computes each one's Default Z.
- **Part 2:** what happens to one cluster from the moment it is targeted for an upgrade until that upgrade ends, and which waiting cluster goes next.
- **Part 3:** how a cluster gets its channel at install, and how the channel changes, whether the customer requests it, SRE overrides it, or the channel reaches end of life.
- **Part 4:** when a payload counts as having passed CI.

Each part lists the inputs and circumstances it handles, then the rules, then examples. The rules give exactly one result for every combination of inputs, and the examples show them applied. To change a behaviour, change a rule; the examples that cite the rule show what changes. The tables keep a fixed layout so that Go table-driven tests can parse them.

**Legend**

- **Versions** are patch numbers in channel `stable-4.20` unless a row says otherwise: `13` means `4.20.13`.
- **Release annotations (Part 1).** An unannotated release passed CI, is not excluded in Cincinnati, and has been listed in the channel for 30 or more days.
  - _(excluded)_ means excluded in Cincinnati.
  - _(CI failed)_ and _(no CI result)_ give the CI outcome.
  - _(2 days old)_ means listed in the channel for 2 days.
- **Channel (Part 1).** Unless a row says otherwise, the channel requires no feature gate and at least one cluster uses it.
- **–** means unset. **none, blocked** means the channel has no default and customers cannot select it (D8).
- **(page)** and **(warn)** after a result mean SRE is paged or warned. A page is urgent; a warning is not.
- The **Rules** column names the rules that decide each row.

## Part 1: Channels and Default Z

These rules apply to every channel. That includes nightly and candidate channels, whose releases share patch numbers; D4 orders them by version instead. Channel discovery comes at the end of this part.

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

**D1. Unreadable sources.** If the channel's release source (G2) or the CI results cannot be read, the default keeps its current value (none if it never had one), and SRE is warned while a source stays unreadable. The other rules apply only when both can be read.

**D2. Eligible release.** A release is eligible when all of these hold:

- It is listed in the channel with exactly one image.
- Its CI result for that image is a pass (V3). No result is not a pass.
- No Cincinnati exclusion names it. An exclusion names a release when it is any of these:
  - a platform-specific risk on that release
  - an exclusion interval containing it
  - a `blocked-edges` entry targeting it, whatever the entry's `from` pattern

**D3. Aged release.** A release is aged when it has been listed in this channel for at least the region's day-offset, counted in days of 24 hours. Time listed in other channels does not count. With a day-offset of 0, every release is aged.

**D4. Landing point.** Take the newest release listed in the channel, whatever its state, and subtract the Z-offset from its patch number. The result is the landing point. There is no landing point if the channel lists no releases or the result is below the oldest listed patch number.

In nightly and candidate channels, several releases share a patch number. There, releases are ordered by semantic version, which sorts nightlies by build time and candidates as ec, then rc, then GA. The landing point is the release that many places below the newest. There is none if the channel lists too few releases.

**D5. Normal candidate.** The normal candidate is the newest listed release at or below the landing point that is both eligible and aged. There is no normal candidate if there is no landing point or no such release. Releases above the landing point are never normal candidates.

**D6. Floor not needed.** If `minVersion` is unset, or the normal candidate is at or above it, the default is the normal candidate, or none if there is no normal candidate.

**D7. Hotfix floor.** Otherwise `minVersion` is set and the normal candidate is below it or missing. The floor release is the listed release whose version equals `minVersion`. It is usable when all of these hold:

- It is listed with exactly one image.
- No exclusion names it.
- Its CI result is a pass or missing. A failed result makes it unusable.

Then:

- If the floor release is usable, it is the default, whatever the Z-offset and day-offset.
- If not, the default is the normal candidate (none if there is none), and SRE is paged while the floor cannot be met. A `minVersion` that is not a valid version, or that names a release the channel does not list, cannot be met.

**D8. No default.** When the result is none:

- `.status.default` is cleared, and the channel's `Selectable` condition is set to False with reason `NoDefault`.
  - The channel is removed from the list of channels customers can select.
  - Installs and channel changes to it are refused.
  - No upgrade starts through it.
  - Clusters already on it stay on it.
- SRE is paged while the channel requires no feature gate and at least one cluster uses it: a cluster is on the channel, or walks through it as an EUS intermediate (C8). Otherwise SRE is warned.
- When the channel has a default again, `Selectable` returns to True.

**D9. Nothing else.** Apart from D1, no other signal changes the default: not the previous default, not the SLO breach alert, and not the state of any cluster.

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

**G1. Allowlist.** Each region's GitOps configuration holds an allowlist. Each entry is a regular expression, matched against the whole channel name, together with the settings for the channels it matches: feature gates, Z-offset, `minVersion`, required acknowledgements, `installsClosedDate` and `eolDate`. A channel takes its settings from the first entry that matches it.

**G2. Channel objects.** A channel's release source is Cincinnati, or Sippy for nightly channels. From Sippy, only nightlies reported as accepted count as listed. The Channel controller keeps a Channel object for every channel that its release source lists and an allowlist entry matches. It never deletes one.

**G3. Disabled channels.** Each Channel object has two conditions:

- `Listed` is False while the channel's release source no longer lists it.
- `Allowed` is False while no allowlist entry matches the channel.

While either is False, the channel is disabled:

- Its `.status.default` is cleared, and `Selectable` is False with reason `Disabled`.
- No install, channel change or upgrade uses it. Clusters already on it stay on it.
- SRE is paged or warned as for a channel with no default (D8).

When both conditions are True again, the channel is enabled and its default is computed as usual. While Cincinnati cannot be read, neither condition changes (D1).

**G4. Selectable reasons.** When several reasons make a channel unselectable, `Selectable` reports the first that applies, in this order: `Disabled`, `NoDefault`, `InstallsClosed`.

**Examples**

Unless a row says otherwise, the allowlist holds these entries, in this order:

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

- **Attempt:** one upgrade of a cluster towards one target release. It runs from L1 to L9.
- **In flight:** the cluster has an attempt that has not ended.
- **Slot:** one unit of `MAX_CONCURRENT_UPGRADES`. A cluster in flight holds exactly one.
- **Healthy on r:** the cluster reports that it runs release r and is Available and not Degraded.
- **Known release:** a release that some channel in the region lists with an image.
- **Waiting:** a cluster waits from the moment it first meets L10's conditions apart from a free slot, until an attempt starts or it stops meeting them.
- **EUS walk in progress:** a cluster admitted through an EUS move (C5) that runs the intermediate minor.

### Controls and circumstances

| Input                                          | Set by                                                            | Circumstances, with examples                                                                                                                                              | Rules       |
| ---------------------------------------------- | ----------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ----------- |
| Cluster report                                 | the cluster                                                       | not yet healthy on the target (T2, T3) · healthy on the target (T1) · loses health and recovers (T4, T5) · healthy on a release other than the target (T15)               | L2, L3, L4  |
| `upgradeSuccessfulTimeout`, `minReadyDuration` | configuration                                                     | reached exactly (T2, T4)                                                                                                                                                  | L3          |
| Pin label                                      | SRE through a ZOA TA, or an internal account through the API (N3) | set to a newer release (T11) · set to the release the cluster ran before (T12, T13) · changed twice in one attempt (T18) · removed (T14) · names an unknown release (T19) | L6, L7, L10 |
| `.status.default`                              | Channel controller                                                | moves on (T8) · drops because the target was excluded (T9, T10)                                                                                                           | L7, L10     |
| Disable upgrades                               | an internal account, through the API (N3)                         | set during an attempt, then a pin change (T17)                                                                                                                            | L7, L10     |
| Cluster deletion                               | customer                                                          | requested during an attempt (T16)                                                                                                                                         | L8          |
| Controller                                     | –                                                                 | stops and restarts (T6, T7)                                                                                                                                               | L2, L7      |
| Cluster health before an attempt               | the cluster                                                       | healthy (T8) · unhealthy (O6) · unhealthy but pinned (O7)                                                                                                                 | L11         |
| Clusters waiting for a free slot               | –                                                                 | pinned (O2) · EUS walk in progress (O3) · others (O1) · tied (O5)                                                                                                         | L12         |

### Rules

**L1. Start.** An attempt starts when a cluster is targeted at a release:

- `TargetedForUpgrade` is written with the release and the current time.
- `.spec.release.image` is set to the release's image.
- The cluster takes a slot, or keeps the slot of the attempt it replaces (L6).

**L2. Times.** Times come from the cluster's own reports: when it became healthy on a release, and when it lost health. They do not depend on when the controller looked, so reconcile intervals and controller outages shift no time.

**L3. Progress.** An attempt is always in exactly one of the states below. Each event moves it as the table shows.

| State       | Meaning                        | Healthy on the target                             | Loses health  | `upgradeSuccessfulTimeout` reached since Targeted | `minReadyDuration` reached since the soak clock started     |
| ----------- | ------------------------------ | ------------------------------------------------- | ------------- | ------------------------------------------------- | ----------------------------------------------------------- |
| Upgrading   | no Successful yet              | → Soaking: write Successful; start the soak clock | no change     | → Stuck                                           | no change                                                   |
| Stuck       | no Successful; timeout reached | → Soaking: write Successful; start the soak clock | no change     | no change                                         | no change                                                   |
| Soaking     | healthy since Successful       | no change                                         | → Interrupted | no change                                         | → Soaked: write Soaked; the attempt ends and frees its slot |
| Interrupted | not healthy after Successful   | → Re-soaking: restart the soak clock              | no change     | no change                                         | no change                                                   |
| Re-soaking  | healthy again after a loss     | no change                                         | → Interrupted | no change                                         | → Soaked: write Soaked; the attempt ends and frees its slot |

Timing details:

- **Healthy on the target** happens at the time the cluster became healthy on the target, but never earlier than the attempt's Targeted time. **Loses health** means the cluster stops being healthy on the target, either because it is unhealthy or because it no longer runs the target.
- **The soak clock** starts at the Successful time and restarts each time health returns.
- **Both thresholds are inclusive.** Reaching exactly `upgradeSuccessfulTimeout` or exactly `minReadyDuration` counts.
- **Events at the same moment** apply in this order: healthy on the target, loses health, timeout reached, soak reached.

**L4. Conditions.**

- Each condition type appears at most once on a cluster and holds a release and a time. Writing a condition replaces the previous one of that type.
- `UpgradeSuccessful` and `UpgradeSuccessfulSoak` count for the current attempt only when they name the target release and their time is at or after the attempt's Targeted time. Older ones stay visible until replaced, but count for nothing.
- `UpgradeSuccessful` is written only for the target release.

**L5. Metrics.** All three are labelled with the channel the cluster had when the attempt started and the target version.

- `seaplane_channel_upgrades_started` counts the distinct clusters ever targeted at that version in that channel. It never decreases. It is stored, so it survives controller restarts and cluster deletions.
- `seaplane_channel_upgrades_stuck` is 1 while the attempt is Stuck.
- `seaplane_channel_upgrades_soak_stuck` is 1 while the attempt is Interrupted or Re-soaking.
- Both stuck metrics page SRE while they are 1. Both drop to 0 when the attempt ends.

**L6. Pins.** The pin is set either by SRE through a ZOA TA or by an internal account through the API (N3). When it is set or changed to a release other than the current target:

- If the pinned release is known, the current attempt ends and a new attempt starts at the pinned release (L1), taking over the slot. The old attempt's stuck and soak-stuck metrics drop to 0.
- If it is not known, nothing changes, and SRE is warned while the pin names an unknown release. This can only happen through a ZOA TA, because the API rejects unknown releases.
- A pin on a cluster that is not in flight is handled by L10.

**L7. No effect on an attempt.** These leave an attempt unchanged:

- removing the pin
- a change of `.status.default`
- an exclusion of the target
- disabling upgrades
- a controller restart

**L8. Deletion.** When deletion of the cluster is requested, its attempt ends: the slot is freed, and both stuck metrics drop to 0.

**L9. End.** An attempt ends only when one of these happens:

- it soaks (L3)
- a pin replaces it (L6)
- the cluster's deletion is requested (L8)

No timeout ends an attempt.

**L10. New attempts.** A cluster that is not in flight starts a new attempt (L1) when L11 allows it, L12 gives it a free slot, and one of these holds:

- It has a pin, the pinned release is known, and the cluster does not run it.
- It has no pin, and its channel target (C8) is newer than the release it runs.

Constraints:

- A pinned cluster follows only its pin.
- The channel target never moves a cluster to an older release.
- A cluster with upgrades disabled starts no attempt towards its channel target. Pin-driven attempts still start.

**L11. Health.** An attempt towards the channel target (no pin) starts only if the cluster is healthy on the release it runs. A pin-driven attempt has no health requirement. SRE is warned while this rule has kept a cluster from an attempt for longer than `unhealthyUpgradeWarnAfter`.

**L12. Free-slot order.** When clusters are waiting for a free slot, they get one in this order:

1. clusters with a pin
2. clusters with an EUS walk in progress
3. all other clusters

Within each group, the cluster that has waited longest goes first. A tie goes to the lower cluster ID.

### Timelines

**Illustrative config:** `minReadyDuration` = 60s, `upgradeSuccessfulTimeout` = 45s. `MAX_CONCURRENT_UPGRADES` has a free slot unless a row says otherwise.

**Conventions**

- Time 0 is when the attempt starts. Before time 0 the cluster runs 13, is healthy on it, and has no upgrade conditions.
- Targeted(r), Successful(r) and Soaked(r) are `TargetedForUpgrade`, `UpgradeSuccessful` and `UpgradeSuccessfulSoak` for release r. Each cell lists the conditions on the cluster.
- **Slot** is `held` while the cluster is in flight.
- In the **stuck** and **soak_stuck** columns, 1 means the metric is 1 for this cluster.
- **started** is `seaplane_channel_upgrades_started{channel="stable-4.20",version}`, assuming no other cluster was ever targeted at that version.
- When two versions are in play, cells read `14:1 15:0`. A bare value applies to every version.
- `–` means the controller is down and exposes nothing.

#### T1: Happy path

Setup: running 13; `.status.default` = 14; no pin; targeted at 14 by the default.

| Time | Event                                     | Conditions                               | Slot | stuck | soak_stuck | started | Rules                       |
| ---- | ----------------------------------------- | ---------------------------------------- | ---- | ----- | ---------- | ------- | --------------------------- |
| 0s   | Targeted; `.spec.release.image` set to 14 | Targeted(14)                             | held | 0     | 0          | 1       | L1                          |
| 30s  | Healthy on 14                             | Targeted(14), Successful(14)             | held | 0     | 0          | 1       | L3: Upgrading → Soaking     |
| 90s  | Healthy for 60s since Successful(14)      | Targeted(14), Successful(14), Soaked(14) | free | 0     | 0          | 1       | L3: Soaking → Soaked        |
| 7d   | No change                                 | Targeted(14), Successful(14), Soaked(14) | free | 0     | 0          | 1       | L5: started never decreases |

#### T2: Stuck at the boundary, then recovers

Setup: as T1.

| Time | Event             | Conditions                               | Slot | stuck | soak_stuck | started | Rules                                           |
| ---- | ----------------- | ---------------------------------------- | ---- | ----- | ---------- | ------- | ----------------------------------------------- |
| 0s   | Targeted          | Targeted(14)                             | held | 0     | 0          | 1       | L1                                              |
| 44s  | Not healthy on 14 | Targeted(14)                             | held | 0     | 0          | 1       | L3: still Upgrading                             |
| 45s  | Not healthy on 14 | Targeted(14)                             | held | 1     | 0          | 1       | L3: Upgrading → Stuck; the timeout is inclusive |
| 120s | Healthy on 14     | Targeted(14), Successful(14)             | held | 0     | 0          | 1       | L3: Stuck → Soaking                             |
| 180s | Healthy for 60s   | Targeted(14), Successful(14), Soaked(14) | free | 0     | 0          | 1       | L3: Soaking → Soaked                            |

#### T3: Stuck, never recovers

Setup: as T1.

| Time | Event                            | Conditions   | Slot | stuck | soak_stuck | started | Rules                                                 |
| ---- | -------------------------------- | ------------ | ---- | ----- | ---------- | ------- | ----------------------------------------------------- |
| 0s   | Targeted                         | Targeted(14) | held | 0     | 0          | 1       | L1                                                    |
| 45s  | Not healthy on 14                | Targeted(14) | held | 1     | 0          | 1       | L3: Upgrading → Stuck                                 |
| 7d   | Still not healthy; no SRE action | Targeted(14) | held | 1     | 0          | 1       | L9: only soaking, a pin, or deletion ends the attempt |

#### T4: Health lost once during soak

Setup: as T1.

| Time | Event                                                     | Conditions                               | Slot | stuck | soak_stuck | started | Rules                                                 |
| ---- | --------------------------------------------------------- | ---------------------------------------- | ---- | ----- | ---------- | ------- | ----------------------------------------------------- |
| 0s   | Targeted                                                  | Targeted(14)                             | held | 0     | 0          | 1       | L1                                                    |
| 30s  | Healthy on 14                                             | Targeted(14), Successful(14)             | held | 0     | 0          | 1       | L3: Upgrading → Soaking                               |
| 45s  | Loses health                                              | Targeted(14), Successful(14)             | held | 0     | 1          | 1       | L3: Soaking → Interrupted                             |
| 75s  | Healthy again                                             | Targeted(14), Successful(14)             | held | 0     | 1          | 1       | L3: Interrupted → Re-soaking; the soak clock restarts |
| 90s  | Healthy; 60s after Successful(14), but 15s since recovery | Targeted(14), Successful(14)             | held | 0     | 1          | 1       | L3: still Re-soaking                                  |
| 135s | Healthy for 60s since 75s                                 | Targeted(14), Successful(14), Soaked(14) | free | 0     | 0          | 1       | L3: Re-soaking → Soaked                               |

#### T5: Health lost twice during soak

Setup: as T1.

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

Setup: as T1; the controller is down from 20s to 50s.

| Time | Event                                          | Conditions                               | Slot | stuck | soak_stuck | started | Rules                            |
| ---- | ---------------------------------------------- | ---------------------------------------- | ---- | ----- | ---------- | ------- | -------------------------------- |
| 0s   | Targeted                                       | Targeted(14)                             | held | 0     | 0          | 1       | L1                               |
| 20s  | Controller stops                               | Targeted(14)                             | held | –     | –          | –       | L7                               |
| 50s  | Controller restarts; cluster not healthy on 14 | Targeted(14)                             | held | 1     | 0          | 1       | L2, L3: Upgrading → Stuck at 45s |
| 60s  | Healthy on 14                                  | Targeted(14), Successful(14)             | held | 0     | 0          | 1       | L3: Stuck → Soaking              |
| 120s | Healthy for 60s                                | Targeted(14), Successful(14), Soaked(14) | free | 0     | 0          | 1       | L3: Soaking → Soaked             |

#### T7: Cluster becomes healthy while the controller is down

Setup: as T1; the controller is down from 20s to 50s; the cluster is healthy on 14 from 30s.

| Time | Event                                                            | Conditions                               | Slot | stuck | soak_stuck | started | Rules                           |
| ---- | ---------------------------------------------------------------- | ---------------------------------------- | ---- | ----- | ---------- | ------- | ------------------------------- |
| 0s   | Targeted                                                         | Targeted(14)                             | held | 0     | 0          | 1       | L1                              |
| 20s  | Controller stops                                                 | Targeted(14)                             | held | –     | –          | –       | L7                              |
| 30s  | Healthy on 14, not yet seen by the controller                    | Targeted(14)                             | held | –     | –          | –       | L2                              |
| 50s  | Controller restarts; the cluster reports healthy on 14 since 30s | Targeted(14), Successful(14)             | held | 0     | 0          | 1       | L2: Successful(14) is dated 30s |
| 90s  | Healthy for 60s since 30s                                        | Targeted(14), Successful(14), Soaked(14) | free | 0     | 0          | 1       | L3: Soaking → Soaked            |

#### T8: `.status.default` advances while in flight, then the next upgrade

Setup: running 13; `.status.default` = 14; no pin; targeted at 14 by the default.

| Time | Event                                      | Conditions                               | Slot | stuck | soak_stuck | started   | Rules                                |
| ---- | ------------------------------------------ | ---------------------------------------- | ---- | ----- | ---------- | --------- | ------------------------------------ |
| 0s   | Targeted                                   | Targeted(14)                             | held | 0     | 0          | 14:1 15:0 | L1                                   |
| 20s  | `.status.default` becomes 15               | Targeted(14)                             | held | 0     | 0          | 14:1 15:0 | L7                                   |
| 30s  | Healthy on 14                              | Targeted(14), Successful(14)             | held | 0     | 0          | 14:1 15:0 | L3: Upgrading → Soaking              |
| 90s  | Healthy for 60s                            | Targeted(14), Successful(14), Soaked(14) | free | 0     | 0          | 14:1 15:0 | L3: Soaking → Soaked                 |
| 100s | Next reconcile, slot free: targeted at 15  | Targeted(15), Successful(14), Soaked(14) | held | 0     | 0          | 14:1 15:1 | L10, L1                              |
| 100s | Alternative: next reconcile, region at cap | Targeted(14), Successful(14), Soaked(14) | free | 0     | 0          | 14:1 15:0 | L10: a new attempt needs a free slot |

#### T9: Target excluded in Cincinnati while in flight

Setup: running 13; releases 13, 14; Z-offset 0; `.status.default` = 14; targeted at 14 by the default.

| Time | Event                                                | Conditions                               | Slot | stuck | soak_stuck | started | Rules                                                      |
| ---- | ---------------------------------------------------- | ---------------------------------------- | ---- | ----- | ---------- | ------- | ---------------------------------------------------------- |
| 0s   | Targeted                                             | Targeted(14)                             | held | 0     | 0          | 1       | L1                                                         |
| 20s  | Cincinnati excludes 14; `.status.default` becomes 13 | Targeted(14)                             | held | 0     | 0          | 1       | L7: the attempt continues onto excluded 14                 |
| 30s  | Healthy on 14                                        | Targeted(14), Successful(14)             | held | 0     | 0          | 1       | L3: Upgrading → Soaking                                    |
| 90s  | Healthy for 60s                                      | Targeted(14), Successful(14), Soaked(14) | free | 0     | 0          | 1       | L3: Soaking → Soaked                                       |
| 100s | Next reconcile: running 14, default 13               | Targeted(14), Successful(14), Soaked(14) | free | 0     | 0          | 1       | L10: the default never moves a cluster to an older release |

#### T10: Target excluded while stuck

Setup: as T9.

| Time | Event                                                | Conditions                               | Slot | stuck | soak_stuck | started | Rules                 |
| ---- | ---------------------------------------------------- | ---------------------------------------- | ---- | ----- | ---------- | ------- | --------------------- |
| 0s   | Targeted                                             | Targeted(14)                             | held | 0     | 0          | 1       | L1                    |
| 45s  | Not healthy on 14                                    | Targeted(14)                             | held | 1     | 0          | 1       | L3: Upgrading → Stuck |
| 60s  | Cincinnati excludes 14; `.status.default` becomes 13 | Targeted(14)                             | held | 1     | 0          | 1       | L7                    |
| 300s | SRE fixes the cluster in place; healthy on 14        | Targeted(14), Successful(14)             | held | 0     | 0          | 1       | L3: Stuck → Soaking   |
| 360s | Healthy for 60s                                      | Targeted(14), Successful(14), Soaked(14) | free | 0     | 0          | 1       | L3: Soaking → Soaked  |

#### T11: SRE pin to a newer Z while in flight

Setup: running 13; `.status.default` = 14; targeted at 14 by the default; SRE then pins 15.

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

Setup: running 13; `.status.default` = 14; targeted at 14 by the default; SRE then pins 13 to roll it back.

| Time | Event                                                                | Conditions                               | Slot | stuck | soak_stuck | started   | Rules                                                                                |
| ---- | -------------------------------------------------------------------- | ---------------------------------------- | ---- | ----- | ---------- | --------- | ------------------------------------------------------------------------------------ |
| 0s   | Targeted                                                             | Targeted(14)                             | held | 0     | 0          | 13:0 14:1 | L1                                                                                   |
| 30s  | Healthy on 14                                                        | Targeted(14), Successful(14)             | held | 0     | 0          | 13:0 14:1 | L3: Upgrading → Soaking                                                              |
| 40s  | Loses health                                                         | Targeted(14), Successful(14)             | held | 0     | 13:0 14:1  | 13:0 14:1 | L3: Soaking → Interrupted                                                            |
| 60s  | SRE sets `seaplane.io/pin-version: 4.20.13`                          | Targeted(13), Successful(14)             | held | 0     | 0          | 13:1 14:1 | L6: a new attempt; soak_stuck for 14 drops to 0. L4: Successful(14) no longer counts |
| 90s  | Healthy on 13                                                        | Targeted(13), Successful(13)             | held | 0     | 0          | 13:1 14:1 | L3: Upgrading → Soaking                                                              |
| 150s | Healthy for 60s                                                      | Targeted(13), Successful(13), Soaked(13) | free | 0     | 0          | 13:1 14:1 | L3: Soaking → Soaked                                                                 |
| 200s | SRE removes the pin; next reconcile, slot free: targeted at 14 again | Targeted(14), Successful(13), Soaked(13) | held | 0     | 0          | 13:1 14:1 | L10, L1. L5: this cluster already counts for 14                                      |

#### T13: Pin to the running release before the cluster left it

Setup: running 13 and healthy on it; targeted at 14 by the default; the upgrade never starts; SRE pins 13.

| Time | Event                                       | Conditions                               | Slot | stuck     | soak_stuck | started   | Rules                                                        |
| ---- | ------------------------------------------- | ---------------------------------------- | ---- | --------- | ---------- | --------- | ------------------------------------------------------------ |
| 0s   | Targeted                                    | Targeted(14)                             | held | 0         | 0          | 13:0 14:1 | L1                                                           |
| 45s  | Still running 13; not healthy on 14         | Targeted(14)                             | held | 13:0 14:1 | 0          | 13:0 14:1 | L3: Upgrading → Stuck                                        |
| 60s  | SRE sets `seaplane.io/pin-version: 4.20.13` | Targeted(13), Successful(13)             | held | 0         | 0          | 13:1 14:1 | L6. L3: Successful(13) is dated 60s, the new attempt's start |
| 120s | Healthy on 13 for 60s since 60s             | Targeted(13), Successful(13), Soaked(13) | free | 0         | 0          | 13:1 14:1 | L3: Soaking → Soaked                                         |

#### T14: Pin removed while in flight

Setup: running 13; `.status.default` = 14; `seaplane.io/pin-version: 4.20.15`; targeted at 15 by the pin.

| Time | Event                                        | Conditions                               | Slot | stuck | soak_stuck | started | Rules                                        |
| ---- | -------------------------------------------- | ---------------------------------------- | ---- | ----- | ---------- | ------- | -------------------------------------------- |
| 0s   | Targeted by the pin                          | Targeted(15)                             | held | 0     | 0          | 1       | L1                                           |
| 20s  | SRE removes the pin; `.status.default` is 14 | Targeted(15)                             | held | 0     | 0          | 1       | L7: the attempt to 15 continues              |
| 30s  | Healthy on 15                                | Targeted(15), Successful(15)             | held | 0     | 0          | 1       | L3: Upgrading → Soaking                      |
| 90s  | Healthy for 60s                              | Targeted(15), Successful(15), Soaked(15) | free | 0     | 0          | 1       | L3: Soaking → Soaked                         |
| 100s | Next reconcile: running 15, default 14       | Targeted(15), Successful(15), Soaked(15) | free | 0     | 0          | 1       | L10: stays on 15 until the default passes it |

#### T15: Healthy on a release other than the target

Setup: running 13; `.status.default` = 14; targeted at 14 by the default; the upgrade does not take and the cluster stays healthy on 13.

| Time | Event               | Conditions   | Slot | stuck | soak_stuck | started | Rules                                         |
| ---- | ------------------- | ------------ | ---- | ----- | ---------- | ------- | --------------------------------------------- |
| 0s   | Targeted            | Targeted(14) | held | 0     | 0          | 1       | L1                                            |
| 30s  | Healthy on 13       | Targeted(14) | held | 0     | 0          | 1       | L4: Successful is written only for the target |
| 45s  | Still healthy on 13 | Targeted(14) | held | 1     | 0          | 1       | L3: Upgrading → Stuck                         |

#### T16: Cluster deleted while in flight

Setup: running 13; targeted at 14 by the default; the customer deletes the cluster while it is stuck.

| Time | Event                                                           | Conditions   | Slot | stuck | soak_stuck | started | Rules                                        |
| ---- | --------------------------------------------------------------- | ------------ | ---- | ----- | ---------- | ------- | -------------------------------------------- |
| 0s   | Targeted                                                        | Targeted(14) | held | 0     | 0          | 1       | L1                                           |
| 45s  | Not healthy on 14                                               | Targeted(14) | held | 1     | 0          | 1       | L3: Upgrading → Stuck                        |
| 60s  | Deletion requested; the Cluster still exists while cleanup runs | Targeted(14) | free | 0     | 0          | 1       | L8                                           |
| 120s | Cluster gone                                                    | –            | free | 0     | 0          | 1       | L5: started still counts the deleted cluster |
| 150s | Controller restarts                                             | –            | free | 0     | 0          | 1       | L5: started is stored                        |

#### T17: Upgrades disabled while in flight, then a pin

Setup: running 13; `.status.default` = 14; no pin; targeted at 14 by the default. An internal account then disables upgrades for the cluster through the API.

| Time | Event                                                               | Conditions                               | Slot | stuck | soak_stuck | started   | Rules                                                                  |
| ---- | ------------------------------------------------------------------- | ---------------------------------------- | ---- | ----- | ---------- | --------- | ---------------------------------------------------------------------- |
| 0s   | Targeted                                                            | Targeted(14)                             | held | 0     | 0          | 14:1 15:0 | L1                                                                     |
| 20s  | Upgrades disabled for the cluster                                   | Targeted(14)                             | held | 0     | 0          | 14:1 15:0 | L7: the attempt continues                                              |
| 30s  | Healthy on 14                                                       | Targeted(14), Successful(14)             | held | 0     | 0          | 14:1 15:0 | L3: Upgrading → Soaking                                                |
| 90s  | Healthy for 60s                                                     | Targeted(14), Successful(14), Soaked(14) | free | 0     | 0          | 14:1 15:0 | L3: Soaking → Soaked                                                   |
| 100s | `.status.default` becomes 15                                        | Targeted(14), Successful(14), Soaked(14) | free | 0     | 0          | 14:1 15:0 | L10: no attempt towards the channel target while upgrades are disabled |
| 120s | The account sets `seaplane.io/pin-version: 4.20.15` through the API | Targeted(15), Successful(14), Soaked(14) | held | 0     | 0          | 14:1 15:1 | L10: a pin-driven attempt still starts; N3                             |

#### T18: The same release targeted twice

Setup: running 13; `.status.default` = 14; targeted at 14 by the default. During a healthy soak, SRE pins 13, then changes the pin to 14 before the rollback starts.

| Time | Event                                                      | Conditions                               | Slot | stuck | soak_stuck | started   | Rules                                                                                                                       |
| ---- | ---------------------------------------------------------- | ---------------------------------------- | ---- | ----- | ---------- | --------- | --------------------------------------------------------------------------------------------------------------------------- |
| 0s   | Targeted                                                   | Targeted(14)                             | held | 0     | 0          | 13:0 14:1 | L1                                                                                                                          |
| 30s  | Healthy on 14                                              | Targeted(14), Successful(14)             | held | 0     | 0          | 13:0 14:1 | L3: Upgrading → Soaking                                                                                                     |
| 40s  | SRE pins 13                                                | Targeted(13), Successful(14)             | held | 0     | 0          | 13:1 14:1 | L6                                                                                                                          |
| 45s  | SRE changes the pin to 14; still healthy on 14             | Targeted(14), Successful(14)             | held | 0     | 0          | 13:1 14:1 | L6. L4: the Successful(14) of 30s does not count, so a new one is written, dated 45s. L5: the cluster already counts for 14 |
| 90s  | Healthy on 14 since 30s; 45s since the new attempt started | Targeted(14), Successful(14)             | held | 0     | 0          | 13:1 14:1 | L3: still Soaking                                                                                                           |
| 105s | Healthy for 60s since 45s                                  | Targeted(14), Successful(14), Soaked(14) | free | 0     | 0          | 13:1 14:1 | L3: Soaking → Soaked                                                                                                        |

#### T19: Pin names an unknown release

Setup: as T1; SRE pins 4.20.99, which no channel lists.

| Time | Event                                       | Conditions                               | Slot | stuck | soak_stuck | started | Rules                                                  |
| ---- | ------------------------------------------- | ---------------------------------------- | ---- | ----- | ---------- | ------- | ------------------------------------------------------ |
| 0s   | Targeted                                    | Targeted(14)                             | held | 0     | 0          | 1       | L1                                                     |
| 20s  | SRE sets `seaplane.io/pin-version: 4.20.99` | Targeted(14)                             | held | 0     | 0          | 1       | L6: unknown release, so nothing changes; SRE is warned |
| 30s  | Healthy on 14                               | Targeted(14), Successful(14)             | held | 0     | 0          | 1       | L3: Upgrading → Soaking                                |
| 90s  | Healthy for 60s                             | Targeted(14), Successful(14), Soaked(14) | free | 0     | 0          | 1       | L3: Soaking → Soaked                                   |
| 100s | Pin still names 4.20.99                     | Targeted(14), Successful(14), Soaked(14) | free | 0     | 0          | 1       | L10: no new attempt; the warning continues (L6)        |

### Slot order examples

**Illustrative setting:** `unhealthyUpgradeWarnAfter` = 7 days. Each row has one free slot. Cluster IDs sort as a < b < c < d < e.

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

A cluster gets its channel at install. The channel then changes in three ways:

- the customer requests it
- SRE overrides it
- the EOL controller moves the cluster off a dying channel

Installs and all three changes require a selectable channel. Part 2 then upgrades the cluster to its channel target. This part writes full versions.

### Terms

- **Running minor:** the minor of the release the cluster runs.
- **Distance:** the target channel's minor minus the running minor. It is undefined when the majors differ.
- **Intermediate channel:** for a two-minor EUS move, the stable channel of the minor in between. For eus-4.20 → eus-4.22 it is stable-4.21.
- **Dying channel:** a channel with `eolDate` set.
- **Next channel:** for a dying channel, the channel of the same group one minor up, or two minors up for EUS. For example, stable-4.20 → stable-4.21 and eus-4.20 → eus-4.22.

### Controls and circumstances

| Input                      | Set by                              | Circumstances, with examples                                                                                                                                                       | Rules          |
| -------------------------- | ----------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | -------------- |
| Install request            | customer, or an internal account    | channel only (A1) · no channel (A2) · raw image (A3–A5) · pin at creation (A6, A7) · raw image and pin (A8) · disable upgrades (A10)                                               | N1–N4          |
| Changes after install      | customer, or an internal account    | pin changed through the API (A12) · pin attempted by a customer account (A13) · unknown pin (A14) · upgrades disabled later (T17)                                                  | N3             |
| Target channel             | customer, SRE override, or EOL flip | same channel (M1) · same minor (M2) · next minor (M4) · two minors to EUS (M12) · two minors to non-EUS (M11) · lower minor (M16) · more than two minors (M17) · other major (M18) | C2, C3         |
| Target channel state       | Channel controller, GitOps          | selectable (M4) · no Default Z (M3) · feature gate missing (M9) · installs closed (M10)                                                                                            | C1             |
| Intermediate channel state | Channel controller, GitOps          | has a Default Z (M12) · no Default Z (M13) · installs closed (M15)                                                                                                                 | C5             |
| Acknowledgements           | customer                            | all given (M4) · one missing (M5) · skipped by an SRE override or an EOL flip (M20, F1)                                                                                            | C4, C5, C9, E5 |
| Node pool versions         | customer                            | within two minors (M4) · three minors behind (M6, M14) · no version reported (M7) · no node pools (M8) · not checked at an EOL flip (F8)                                           | C6, E5, E6     |
| Upgrade in flight          | Part 2                              | yes (M19, F4)                                                                                                                                                                      | C7, E5         |
| `installsClosedDate`       | GitOps                              | passed (T21)                                                                                                                                                                       | E1, E2         |
| `eolDate`                  | GitOps                              | set (T21) · passed (F11)                                                                                                                                                           | E3–E7          |
| Customer notice            | notification service                | delivered on time (T21) · delivered late (T22) · not delivered (F9)                                                                                                                | E3, E4, E7     |
| Pin                        | SRE                                 | set on a cluster of a dying channel (T23, F5)                                                                                                                                      | E2, E5, E7     |

### Rules

**N1. Channel required.** Every install names a channel, and the channel must be selectable for the account (C1). This holds even when an internal control supplies the release.

**N2. Release.** The cluster installs its channel's Default Z, unless an internal control (N3) supplies the release.

**N3. Internal controls.** Each control is an API field with its own feature gate. Gates are granted per AWS account, and only to internal, non-production accounts. A request that uses a control without its gate is rejected. Customer accounts have none of these gates; SRE pins their clusters through a ZOA TA instead.

- **Raw image, at install:** the cluster installs the given image instead of the Default Z, without validation. Afterwards it upgrades like any other cluster on its channel.
- **Pin, at install and afterwards:** at install, the cluster installs the pinned release. Afterwards, setting, changing or removing the pin works exactly like an SRE pin (L6, L7, L10). A pin naming an unknown release is rejected.
- **Disable upgrades, at install and afterwards:** the cluster starts no attempt towards its channel target, but pin-driven attempts still start (L10).

**N4. One release source.** A request that supplies both a raw image and a pin is rejected.

**C1. Selectable target.** A channel change is rejected unless the target channel is selectable for the cluster's account. That means all of these hold:

- the channel exists and is enabled (G3)
- the account has its feature gates
- its `installsClosedDate` has not passed
- it has a Default Z (D8)

**C2. Same channel.** Setting the channel the cluster already has changes nothing.

**C3. Distance.** The distance decides which checks apply:

- 0: a same-minor switch, accepted with no further checks
- 1: a minor move (C4)
- 2, when the target is an EUS channel: an EUS move (C5)
- anything else is rejected: a lower minor, a different major, two minors to a non-EUS channel, or more than two minors

**C4. Minor move.** It is rejected if the request lacks an acknowledgement the target channel requires, or if the skew check (C6) fails for the target minor.

**C5. EUS move.** It is rejected if any of these holds:

- the intermediate channel has no Default Z
- the request lacks an acknowledgement required by the intermediate channel or the target channel
- the skew check (C6) fails for the intermediate minor or the target minor

The intermediate channel does not need to be selectable, because an EUS move may walk through a minor whose installs have closed.

**C6. Skew check.** The check fails for a minor when any node pool does one of these:

- runs a release three or more minors below it
- runs a different major
- reports no version

A cluster with no node pools passes.

**C7. In-flight upgrades.** A channel change may be made while an upgrade is in flight. The attempt continues unchanged (L7), and the new channel applies when the next attempt starts.

**C8. Channel target.** The channel target is the release Part 2 upgrades the cluster to (L10):

- distance 0 or 1: the channel's Default Z
- distance 2 (EUS): the intermediate channel's Default Z. Once the cluster runs the intermediate minor, the distance is 1.
- any other distance: none

For D8, a cluster walking through an intermediate channel counts as using it.

**C9. Who may change the channel.**

- The customer, through the API, subject to C1–C6.
- SRE, through the channel-override ZOA TA, subject to the same checks except acknowledgements.
- The EOL controller, as E5 describes.

**E1. Installs closed.** From `installsClosedDate`, the channel's `Selectable` condition is False with reason `InstallsClosed`. When other reasons also apply, G4 decides which one it reports. The Default Z is still computed, and clusters on the channel keep upgrading.

**E2. EOL-scheduled channels.** A channel is EOL-scheduled once `installsClosedDate` or `eolDate` is set. Every pinned cluster raises an alert: it warns, and it pages while the cluster's channel is EOL-scheduled.

**E3. Notice.** Two GitOps settings shape the schedule:

- `eolNoticeLeadTime`: how long before its flip a customer must be told
- `eolFlipMargin`: how long before `eolDate` flips are scheduled

From `eolDate − eolFlipMargin − eolNoticeLeadTime`, every cluster on the dying channel is sent one notice giving its flip time. A failed delivery is retried until it succeeds.

**E4. Flip time.** A cluster's flip time is the later of these two times:

- `eolDate − eolFlipMargin`
- the time its notice was delivered, plus `eolNoticeLeadTime`

A cluster whose notice has not been delivered has no flip time.

**E5. Flip.** From its flip time, a cluster on the dying channel is moved to the next channel when all of these hold:

- it has no pin
- it is not in flight
- it runs the dying channel's Default Z or a newer release
- the next channel is selectable (C1)
- the distance to it is admissible (C3)
- for an EUS move, the intermediate channel has a Default Z (C5)

The acknowledgement and skew checks that C4 and C5 would otherwise apply are not run for a flip.

The flip sets `.spec.channel` to the next channel. Part 2 then upgrades the cluster to its channel target (C8).

**E6. Guardrails.** EOL never bypasses a pin, an exclusion, or CI. A cluster that cannot be moved stays on the dying channel, also after `eolDate`. The platform does not upgrade node pools, and does not hold the flip back for them: a cluster whose node pools are outside the new minor's skew is still moved. The notice (E3) is what gives the customer the lead time to move them first.

**E7. Escalation.** SRE is paged for a cluster on a dying channel while any of these holds:

- its flip time is after `eolDate`, or it has no flip time and `eolDate − eolNoticeLeadTime` has passed
- its flip time has passed, and it cannot be moved because it is pinned, the dying channel has no Default Z, or the move fails a check
- `eolDate` has passed

Before `eolDate`, two situations do not page: being in flight, and still upgrading towards the dying channel's Default Z.

### Install examples

Unless a row says otherwise:

- stable-4.20 is selectable, and its Default Z is 4.20.15
- the account has none of the internal feature gates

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

Unless a row says otherwise:

- the cluster runs 4.20.13
- every channel exists, is selectable and has a Default Z
- the request includes every required acknowledgement
- all node pools run 4.20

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

#### T20: EUS walk after M12

Setup: stable-4.21's Default Z is 4.21.7; eus-4.22's Default Z is 4.22.1. Times are illustrative.

| Time | Event                   | Channel target           | Running | Slot | Rules                         |
| ---- | ----------------------- | ------------------------ | ------- | ---- | ----------------------------- |
| 0    | Channel set to eus-4.22 | 4.21.7, from stable-4.21 | 4.20.13 | free | C5, C8                        |
| 0    | Targeted at 4.21.7      | 4.21.7, from stable-4.21 | 4.20.13 | held | L10, L1                       |
| 1h   | Soaked on 4.21.7        | 4.22.1, from eus-4.22    | 4.21.7  | free | L3; C8: the distance is now 1 |
| 1h   | Targeted at 4.22.1      | 4.22.1, from eus-4.22    | 4.21.7  | held | L10, L1                       |
| 2h   | Soaked on 4.22.1        | 4.22.1, from eus-4.22    | 4.22.1  | free | L3                            |

### End of life examples

**Illustrative settings:** `eolNoticeLeadTime` = 30 days, `eolFlipMargin` = 10 days. D is `eolDate`.

Unless a row says otherwise:

- the cluster is on stable-4.20, whose Default Z is 4.20.15
- the next channel is stable-4.21, whose Default Z is 4.21.7
- `installsClosedDate` is D − 60d
- node pools run 4.20

#### Flip decisions

Each row describes the cluster at its flip time. The notice was delivered, the cluster is not pinned, and it is not in flight, unless the row says otherwise.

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

Setup: as T21; notifications are down until D − 20d.

| Time    | Event                             | `.spec.channel` | Running | Notice    | SRE  | Rules                                    |
| ------- | --------------------------------- | --------------- | ------- | --------- | ---- | ---------------------------------------- |
| D − 40d | Notice cannot be delivered        | stable-4.20     | 4.20.15 | retrying  | –    | E3                                       |
| D − 30d | Still undelivered                 | stable-4.20     | 4.20.15 | retrying  | page | E7: no flip time, and D − 30d has passed |
| D − 20d | Notice delivered; flip at D + 10d | stable-4.20     | 4.20.15 | delivered | page | E4; E7: the flip time is after D         |
| D + 10d | Flip                              | stable-4.21     | 4.20.15 | delivered | –    | E5                                       |

#### T23: Pinned cluster

Setup: as T21; the cluster is pinned to 4.20.13.

| Time    | Event                                    | `.spec.channel` | Running | Notice                     | SRE  | Rules                                                        |
| ------- | ---------------------------------------- | --------------- | ------- | -------------------------- | ---- | ------------------------------------------------------------ |
| D − 60d | `installsClosedDate` passes              | stable-4.20     | 4.20.13 | –                          | page | E2: the pin alert now pages                                  |
| D − 40d | Notice delivered                         | stable-4.20     | 4.20.13 | delivered; flip at D − 10d | page | E3, E2                                                       |
| D − 10d | Flip time; pinned, so not moved          | stable-4.20     | 4.20.13 | delivered                  | page | E5, E7                                                       |
| D − 5d  | SRE removes the pin; targeted at 4.20.15 | stable-4.20     | 4.20.13 | delivered                  | –    | L10; E7: upgrading towards the dying Default Z does not page |
| D − 4d  | Soaked on 4.20.15; flipped               | stable-4.21     | 4.20.15 | delivered                  | –    | E5                                                           |

## Part 4: CI results

A payload's CI result decides whether it can become a Default Z (D2, D7). This part defines how that result is produced.

### Controls and circumstances

| Input                                   | Set by       | Circumstances, with examples                                                         | Rules |
| --------------------------------------- | ------------ | ------------------------------------------------------------------------------------ | ----- |
| Releases running or pinned in the fleet | every region | on the target's minor (X1) · on the minor below (X3) · added after a run starts (X4) | V1    |
| Test cadence                            | CI           | nightly (X1) · candidate (X2) · candidate that is a Y+1 target (X3)                  | V1    |
| Pairing results in one run              | CI           | all passed (R1) · one failed (R8) · some still running (R7)                          | V2    |
| Runs over time                          | CI           | pending (R2) · a newer pass or fail (R3–R5) · old (R6)                               | V3    |

### Rules

**V1. Matrix.** A CI run tests one payload, the target. When the run starts, it fixes its source releases: every release, other than the target, that is running or pinned in any region on the target's minor. For a candidate that is a Y+1 target, the sources also include those on the minor below. Nightly runs use sources on the target's minor only. Each pairing installs the source, upgrades it to the target, and runs the e2e suite. The run also installs the target directly.

**V2. Run result.** A run fails as soon as any pairing fails, and passes when every pairing has passed. Until then it is pending. A failed nightly run triggers a revert request to OCP.

**V3. Payload result.** A payload's CI result is the result of its most recent run that passed or failed.

- A newer finished run always replaces an older one, whichever way either went.
- A pending run changes nothing.
- Results never expire.
- A payload with no finished run has no result, which is not a pass (D2).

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

These follow from the rules and must hold at all times. Randomized fleet simulations check them.

| #   | Invariant                                                                                                                                                 | Follows from   |
| --- | --------------------------------------------------------------------------------------------------------------------------------------------------------- | -------------- |
| I1  | The number of clusters in flight in a region never exceeds `MAX_CONCURRENT_UPGRADES`.                                                                     | L1, L6, L10    |
| I2  | A cluster holds a slot exactly while it is in flight, and never more than one.                                                                            | L1, L9         |
| I3  | No timeout frees a slot. Only soaking, a pin, or a deletion request ends an attempt.                                                                      | L9             |
| I4  | Unless SRE sets or changes a pin, an in-flight cluster's target never changes.                                                                            | L6, L7         |
| I5  | Without a pin, a cluster is never targeted at a release older than the one it runs.                                                                       | L10            |
| I6  | The stuck and soak-stuck metrics are never both 1 for the same attempt.                                                                                   | L3, L5         |
| I7  | `seaplane_channel_upgrades_started` never decreases.                                                                                                      | L5             |
| I8  | A controller restart changes no state, condition or metric value.                                                                                         | L2, L5, L7     |
| I9  | The default depends only on the current inputs, except that it keeps its value while a source cannot be read.                                             | D1, D9         |
| I10 | The default is never an excluded release.                                                                                                                 | D2, D7         |
| I11 | The default never has a failed CI result, and it lacks a CI pass only when it is the floor release.                                                       | D2, D7         |
| I12 | When `minVersion` is set, the default is at or above it, or SRE is paged.                                                                                 | D6, D7         |
| I13 | Without `minVersion`, the default is never above the landing point.                                                                                       | D5, D6         |
| I14 | Without `minVersion`, the default is always aged.                                                                                                         | D5, D6         |
| I15 | With the same inputs apart from the day-offset, a region with a larger day-offset never has a newer default.                                              | D3, D5, D7     |
| I16 | The SLO breach alert never changes the default.                                                                                                           | D9             |
| I17 | A channel without a default is never selectable.                                                                                                          | D8             |
| I18 | A channel change never lowers a cluster's minor or changes its major.                                                                                     | C3             |
| I19 | When a customer or SRE move is admitted, every node pool is within two minors of each control-plane minor the move passes through. An EOL flip is exempt. | C4, C5, C6, E5 |
| I20 | EOL never moves a pinned cluster, and never bypasses an exclusion or CI.                                                                                  | E5, E6         |
| I21 | Every customer is notified at least `eolNoticeLeadTime` before their cluster is flipped.                                                                  | E3, E4, E5     |
| I22 | From `eolDate`, every cluster still on a dying channel pages SRE.                                                                                         | E7             |
| I23 | A disabled channel never has a default and is never selectable.                                                                                           | G3             |
| I24 | Every cluster is installed on a channel that was selectable at the time.                                                                                  | N1             |
| I25 | Without a pin, an unhealthy cluster never starts an attempt.                                                                                              | L11            |
| I26 | A waiting pinned cluster is never passed over for an unpinned one.                                                                                        | L12            |
| I27 | A payload's CI result always comes from its most recent finished run.                                                                                     | V3             |
| I28 | A cluster with upgrades disabled is never upgraded except through its pin.                                                                                | L10, N3        |
| I29 | No upgrade, including an EOL flip, ever changes a node pool's version.                                                                                    | E6             |
