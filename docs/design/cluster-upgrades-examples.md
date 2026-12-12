# Cluster Upgrades: Rules and Examples

This document makes two parts of [ROSA V2 Cluster Upgrades](cluster-upgrades.md) precise:

- how the Channel controller computes a channel's Default Z
- what happens to one cluster from the moment it is targeted for an upgrade until that upgrade ends

Each part lists the inputs and circumstances it handles, then the rules, then examples. The rules give exactly one result for every combination of inputs, and the examples show them applied. To change a behaviour, change a rule; the examples that cite the rule show what changes. The tables keep a fixed layout so that Go table-driven tests can parse them.

Not covered here:

- install and channel-change admission
- multi-minor EUS moves
- which waiting cluster gets a free slot
- whether an unhealthy cluster may start an upgrade
- nightly and candidate channels
- EOL and CI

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

## Part 1: Default Z

These rules apply to channels whose releases are numbered major.minor.patch, such as fast, stable and eus channels.

### Controls and circumstances

| Input                          | Set by                         | Circumstances, with examples                                                                                                                                                                                                                                                                           | Rules      |
| ------------------------------ | ------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | ---------- |
| Releases listed in the channel | Cincinnati                     | several (#1) · one (#26) · none (#29) · a gap in patch numbers (#28) · one version with two images (#46)                                                                                                                                                                                               | D2, D4, D5 |
| Exclusions                     | SRE, in Cincinnati             | none (#1) · platform-specific risk (#3) · exclusion interval (#7, #8) · `blocked-edges` entry for only some `from` versions (#47) · added after the release became the default (#11, #12)                                                                                                              | D2         |
| CI result per release          | CI                             | passed (#1) · failed (#14, #15) · no result (#16)                                                                                                                                                                                                                                                      | D2, D7     |
| Time listed in this channel    | Cincinnati                     | longer than the day-offset (#17) · exactly the day-offset (#19) · shorter (#18, #23) · listed longer in another channel (#25)                                                                                                                                                                          | D3         |
| Z-offset                       | GitOps, per channel            | 0 (#1) · 1 (#2) · 2 or more (#28) · reaching past the oldest release (#26, #27) · counted from an ineligible newest release (#4, #22, #48)                                                                                                                                                             | D4         |
| Day-offset                     | GitOps, per region             | 0 (#17) · positive (#18) · different in two regions (#20, #21)                                                                                                                                                                                                                                         | D3         |
| `minVersion`                   | GitOps, per region and channel | unset (#1) · at or below the normal candidate (#30, #31, #43) · above it (#32, #33) · no normal candidate (#41) · floor release excluded (#35, #36, #42) · floor release CI failed (#38, #40) · floor release has no CI result (#39) · floor release not listed (#34, #37) · not a valid version (#45) | D6, D7     |
| Channel access                 | GitOps feature gates           | public (#9) · requires a feature gate (#50)                                                                                                                                                                                                                                                            | D8         |
| Clusters using the channel     | customers                      | at least one (#9) · none (#49)                                                                                                                                                                                                                                                                         | D8         |
| Source availability            | –                              | Cincinnati or CI results unreadable (#44)                                                                                                                                                                                                                                                              | D1         |
| Other signals                  | –                              | SLO breach alert firing (#13)                                                                                                                                                                                                                                                                          | D9         |

### Rules

**D1. Unreadable sources.** If Cincinnati or the CI results cannot be read, the default keeps its current value (none if it never had one), and SRE is warned while a source stays unreadable. The other rules apply only when both sources can be read.

**D2. Eligible release.** A release is eligible when all of these hold:

- It is listed in the channel with exactly one image.
- CI has passed for that image. No result is not a pass.
- No Cincinnati exclusion names it. An exclusion names a release when it is any of these:
  - a platform-specific risk on that release
  - an exclusion interval containing it
  - a `blocked-edges` entry targeting it, whatever the entry's `from` pattern

**D3. Aged release.** A release is aged when it has been listed in this channel for at least the region's day-offset, counted in days of 24 hours. Time listed in other channels does not count. With a day-offset of 0, every release is aged.

**D4. Landing point.** Take the newest release listed in the channel, whatever its state, and subtract the Z-offset from its patch number. The result is the landing point. There is no landing point if the channel lists no releases or the result is below the oldest listed patch number.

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
- SRE is paged while the channel requires no feature gate and at least one cluster uses it. Otherwise SRE is warned.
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

## Part 2: Upgrade lifecycle

### Terms

- **Attempt:** one upgrade of a cluster towards one target release. It runs from L1 to L9.
- **In flight:** the cluster has an attempt that has not ended.
- **Slot:** one unit of `MAX_CONCURRENT_UPGRADES`. A cluster in flight holds exactly one.
- **Healthy on r:** the cluster reports that it runs release r and is Available and not Degraded.
- **Known release:** a release that some channel in the region lists with an image.

### Controls and circumstances

| Input                                          | Set by                | Circumstances, with examples                                                                                                                                              | Rules       |
| ---------------------------------------------- | --------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ----------- |
| Cluster report                                 | the cluster           | not yet healthy on the target (T2, T3) · healthy on the target (T1) · loses health and recovers (T4, T5) · healthy on a release other than the target (T15)               | L2, L3, L4  |
| `upgradeSuccessfulTimeout`, `minReadyDuration` | configuration         | reached exactly (T2, T4)                                                                                                                                                  | L3          |
| Pin label                                      | SRE, through a ZOA TA | set to a newer release (T11) · set to the release the cluster ran before (T12, T13) · changed twice in one attempt (T18) · removed (T14) · names an unknown release (T19) | L6, L7, L10 |
| `.status.default`                              | Channel controller    | moves on (T8) · drops because the target was excluded (T9, T10)                                                                                                           | L7, L10     |
| Disable upgrades                               | feature gate          | set during an attempt (T17)                                                                                                                                               | L7, L10     |
| Cluster deletion                               | customer              | requested during an attempt (T16)                                                                                                                                         | L8          |
| Controller                                     | –                     | stops and restarts (T6, T7)                                                                                                                                               | L2, L7      |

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

**L6. Pins.** When SRE sets or changes the pin to a release other than the current target:

- If the pinned release is known, the current attempt ends and a new attempt starts at the pinned release (L1), taking over the slot. The old attempt's stuck and soak-stuck metrics drop to 0.
- If it is not known, nothing changes, and SRE is warned while the pin names an unknown release.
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

**L10. New attempts.** A cluster that is not in flight starts a new attempt (L1) when a slot is free and one of these holds:

- It has a pin, the pinned release is known, and the cluster does not run it.
- It has no pin, and its channel's default is newer than the release it runs.

Constraints:

- A pinned cluster follows only its pin.
- The default never moves a cluster to an older release.
- A cluster with upgrades disabled starts no new attempt.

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

Setup: running 13; `.status.default` = 14; targeted at 14 by the default; SRE then pins 13 through the rollback TA.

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

#### T17: Upgrades disabled while in flight

Setup: running 13; `.status.default` = 14; no pin; targeted at 14 by the default. The disable-upgrades feature gate is then set on the cluster.

| Time | Event                             | Conditions                               | Slot | stuck | soak_stuck | started   | Rules                                           |
| ---- | --------------------------------- | ---------------------------------------- | ---- | ----- | ---------- | --------- | ----------------------------------------------- |
| 0s   | Targeted                          | Targeted(14)                             | held | 0     | 0          | 14:1 15:0 | L1                                              |
| 20s  | Upgrades disabled for the cluster | Targeted(14)                             | held | 0     | 0          | 14:1 15:0 | L7: the attempt continues                       |
| 30s  | Healthy on 14                     | Targeted(14), Successful(14)             | held | 0     | 0          | 14:1 15:0 | L3: Upgrading → Soaking                         |
| 90s  | Healthy for 60s                   | Targeted(14), Successful(14), Soaked(14) | free | 0     | 0          | 14:1 15:0 | L3: Soaking → Soaked                            |
| 100s | `.status.default` becomes 15      | Targeted(14), Successful(14), Soaked(14) | free | 0     | 0          | 14:1 15:0 | L10: no new attempt while upgrades are disabled |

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

## Part 3: Invariants

These follow from the rules and must hold at all times. Randomized fleet simulations check them.

| #   | Invariant                                                                                                     | Follows from |
| --- | ------------------------------------------------------------------------------------------------------------- | ------------ |
| I1  | The number of clusters in flight in a region never exceeds `MAX_CONCURRENT_UPGRADES`.                         | L1, L6, L10  |
| I2  | A cluster holds a slot exactly while it is in flight, and never more than one.                                | L1, L9       |
| I3  | No timeout frees a slot. Only soaking, a pin, or a deletion request ends an attempt.                          | L9           |
| I4  | Unless SRE sets or changes a pin, an in-flight cluster's target never changes.                                | L6, L7       |
| I5  | Without a pin, a cluster is never targeted at a release older than the one it runs.                           | L10          |
| I6  | The stuck and soak-stuck metrics are never both 1 for the same attempt.                                       | L3, L5       |
| I7  | `seaplane_channel_upgrades_started` never decreases.                                                          | L5           |
| I8  | A controller restart changes no state, condition or metric value.                                             | L2, L5, L7   |
| I9  | The default depends only on the current inputs, except that it keeps its value while a source cannot be read. | D1, D9       |
| I10 | The default is never an excluded release.                                                                     | D2, D7       |
| I11 | The default never has a failed CI result, and it lacks a CI pass only when it is the floor release.           | D2, D7       |
| I12 | When `minVersion` is set, the default is at or above it, or SRE is paged.                                     | D6, D7       |
| I13 | Without `minVersion`, the default is never above the landing point.                                           | D5, D6       |
| I14 | Without `minVersion`, the default is always aged.                                                             | D5, D6       |
| I15 | With the same inputs apart from the day-offset, a region with a larger day-offset never has a newer default.  | D3, D5, D7   |
| I16 | The SLO breach alert never changes the default.                                                               | D9           |
| I17 | A channel without a default is never selectable.                                                              | D8           |
