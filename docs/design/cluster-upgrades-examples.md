# Cluster Upgrades: Behaviour by Example

This document restates two decisions from [cluster-upgrades.md](cluster-upgrades.md) as concrete examples: how the Channel controller computes `.status.default`, and what happens to one cluster from `TargetedForUpgrade` until its slot is freed. Each row can be checked against the design on its own. Where the design does not decide a value, the row shows **?** and points to a numbered question in Part 4. The tables keep a fixed layout so that Go table-driven tests can parse them later.

## How this document is used

- **Source of truth.** `cluster-upgrades.md` is the design. This document only restates it as examples. When a row looks wrong, fix whichever of the two is wrong.
- **Open questions.** Answer a **?** by editing the design. Then fill in the row and cite the new design text. Accept a **Confirm:** row by deleting the note. If the result isn't what you want, change the design.
- **Tests.** Go table-driven tests will parse these tables. A failing row means either a Go bug or a design change, and the design author decides which. The invariants in Part 3 are checked with the fleet simulator on randomized scenarios.
- **Editing.** Keep each quote an exact substring of the design so it can be grepped. Keep each table's columns. Add new cases as new rows at the end, without renumbering, because the questions and tests refer to row numbers.
- **History.** The first draft (Default Z rows #1–#44, timelines T1–T16, Q1–Q21) was written from the design alone, without looking at any implementation. It replaces a jq rules model, retired on 2026-12-12 because it was hard to read. That model's open questions were added afterwards as rows #45–#47, timelines T17–T18, Q22–Q26 and the Later list. These additions fill in values only where the design is explicit.

**Legend**

- **Versions** are patch numbers in channel `stable-4.20` unless a row says otherwise: `13` means `4.20.13`.
- **Release annotations (Part 1).** An unannotated release passed CI, is not excluded in Cincinnati, and was released 30 or more days ago. *(excluded)* means excluded in Cincinnati (a platform-specific risk or an exclusion interval). *(CI failed)* and *(no CI result)* give the CI outcome. *(2 days old)* means released 2 days ago.
- **Z-offset** is set per row. The design's starting values are 0 for fast and 1 for stable/eus, but each row applies the offset it shows.
- **–** means unset. **none** means the computation yields no valid Default Z. What `.status.default` then stores is Q2.
- **?** means the design is silent or two passages disagree. The Design basis cell names the question.
- **Confirm:** means the design is explicit, but the result may surprise a reader.
- **Design basis** gives a section name and a quote that is an exact substring of `cluster-upgrades.md`, backticks included, so it can be grepped.

## Part 1: Default Z

### Inputs

| Input | Meaning | Where it comes from according to the design | Example value |
|---|---|---|---|
| Releases in the channel | Z-releases listed in the channel, oldest to newest | Cincinnati: "Query Cincinnati (and sippy for nightlies) for new-Z discovery" | 13, 14, 15 |
| Release image | Image stored with the chosen version | Cincinnati: "the Channel controller resolves the image from Cincinnati and sets it" | digest of 4.20.14 |
| Release date | The date the day-offset is measured from | Not stated. Block 3 says "measured from the Z's release date" but names no source (Q6) | 15 released 2 days ago |
| Cincinnati exclusions | Platform-specific Z risks and SRE exclusion intervals | Cincinnati graph data: "Cincinnati is the only exclusion store" | 15 excluded; interval `[4.20.14, 4.20.18)` |
| CI result per release | Passed, failed, or no result yet | Not stated. Sippy is named only "for nightlies" (Q4, Q5) | 15: CI failed |
| Z-offset | How many releases to back off from the newest (stability tier) | Per channel, GitOps: "all GitOps-delivered" | stable-4.20: 1; fast-4.20: 0 |
| Day-offset | Days a release must be out before this region adopts it | Per region, GitOps: "a per-region delay delivered by GitOps" | region A: 1; region B: 5 |
| `minVersion` | Hotfix floor on the Default Z | `.spec.minVersion` on the region's Channel CR: "a per region GitOps-delivered floor" | 15, or unset |
| Current time | Needed to age releases against the day-offset | Not stated (implicit) | now |
| Cincinnati reachability | Whether the read succeeds | Not stated (Q10) | unreachable for 1 h |
| Previous `.status.default` | Last computed value | Not an input: "Default Z computation re-runs from scratch every reconcile" | 14 |
| SLO breach alert | Pages SRE about one version | Not an input: "The controller takes no automatic action on `.status.default`" | firing for 15 |

### Values to cover

| Input | Classes |
|---|---|
| Release state | R1 eligible · R2 excluded · R3 excluded by an interval · R4 excluded after it became the default · R5 CI failed · R6 no CI result · R7 younger than the day-offset · R8 exactly as old as the day-offset · R9 different age in another channel · R10 two images for one version · R11 blocked only for upgrades from some versions |
| List shape | L1 newest release ineligible · L2 release the offset lands on ineligible · L3 consecutive ineligible releases · L4 every release ineligible · L5 a single release · L6 gap in patch numbers · L7 no releases |
| Z-offset | Z0 0 (fast) · Z1 1 (stable) · Z2 2 or more, inside the list · Z3 equal to the number of releases · Z4 larger than the number of releases |
| Day-offset | D0 0 · D1 positive · D2 two regions with different values on the same releases |
| `minVersion` | M0 unset · M1 below the normal default · M2 equal to it · M3 above it · M4 between two releases · M5 on an excluded release, higher eligible release present · M6 on an excluded release, none higher · M7 above every release · M8 floor release CI failed or no CI result · M9 floor release younger than the day-offset · M10 normal walk finds nothing · M11 floor release excluded after it became the default · M12 normal default passes the floor · M13 not a valid version |
| Other | X1 Cincinnati unreachable · X2 SLO breach alert firing |

### Examples

| # | Releases in channel (oldest → newest) | Z-offset | Day-offset | minVersion | Default | Design basis |
|---|---|---|---|---|---|---|
| 1 | 13, 14, 15 | 0 | 0 | – | 15 | Default Z: "fast at 0 (the latest available Z)" |
| 2 | 13, 14, 15 | 1 | 0 | – | 14 | Default Z: "stable/eus at 1 (latest minus one)" |
| 3 | 13, 14, 15 *(excluded)* | 0 | 0 | – | 14 | Block 3: "skip any Z excluded in Cincinnati" |
| 4 | 13, 14, 15 *(excluded)* | 1 | 0 | – | **?** | Q1: 14 if counted from the newest listed release, 13 if from the newest non-excluded one |
| 5 | 13, 14 *(excluded)*, 15 | 1 | 0 | – | 13 | Block 3: "then walk further back past any Z that fails either filter" **Confirm:** the walk never moves forward to eligible 15 |
| 6 | 12, 13 *(excluded)*, 14 *(excluded)*, 15 | 1 | 0 | – | 12 | Block 3: "then walk further back past any Z that fails either filter" |
| 7 | 13, 14 *(excluded)*, 15 *(excluded)*, 16 *(excluded)*, 17 *(excluded)*, 18 | 0 | 0 | – | 18 | SRE Controls: "e.g. `[4.22.14, 4.22.18)`" (here `[4.20.14, 4.20.18)`; the upper bound is open, so 18 is not excluded) |
| 8 | 13, 14 *(excluded)*, 15 *(excluded)*, 16 *(excluded)*, 17 *(excluded)*, 18 | 1 | 0 | – | 13 | Block 3: "then walk further back past any Z that fails either filter" (same interval as #7) |
| 9 | 13 *(excluded)*, 14 *(excluded)*, 15 | 1 | 0 | – | none | Block 3: "then walk further back past any Z that fails either filter"; stored value and alert: Q2, Q3 **Confirm:** no default although 15 is eligible |
| 10 | 13 *(excluded)*, 14 *(excluded)*, 15 *(excluded)* | 0 | 0 | – | none | Block 6: "`.status.default` has no eligible target left"; stored value and alert: Q2, Q3 |
| 11 | 13, 14, 15 *(excluded; was the default)* | 0 | 0 | – | 14 | Block 3: "`.status.default` regresses to the previous eligible Z" |
| 12 | 13, 14 *(excluded; was the default)*, 15 | 1 | 0 | – | 13 | Block 3: "`.status.default` regresses to the previous eligible Z" |
| 13 | 13, 14, 15 *(SLO breach alert firing)* | 0 | 0 | – | 15 | Block 3: "The controller takes no automatic action on `.status.default`" **Confirm:** the default stays on 15 until SRE records an exclusion |
| 14 | 13, 14, 15 *(CI failed)* | 0 | 0 | – | **?** | Q4: 15 if the walk has only its two filters, 14 if the CI requirement applies |
| 15 | 13 *(CI failed)*, 14 *(CI failed)*, 15 *(CI failed)* | 0 | 0 | – | **?** | Q4: 15, or none (then Q2, Q3) |
| 16 | 13, 14, 15 *(no CI result)* | 0 | 0 | – | **?** | Q4, Q5 |
| 17 | 13, 14, 15 *(1 day old)* | 0 | 0 | – | 15 | Cross-Region Promotion: "for at least that many days" |
| 18 | 13, 14, 15 *(1 day old)* | 0 | 2 | – | 14 | Block 3: "skip any Z that has not yet been out for the region's day-offset" |
| 19 | 13, 14, 15 *(2 days old)* | 0 | 2 | – | 15 | Cross-Region Promotion: "for at least that many days" |
| 20 | 13, 14, 15 *(2 days old)* | 0 | 1 | – | 15 | Block 1: "the same channel name can resolve to a different `.status.default` in different regions" (region A) |
| 21 | 13, 14, 15 *(2 days old)* | 0 | 5 | – | 14 | Block 3: "skip any Z that has not yet been out for the region's day-offset" (region B, same releases as #20) |
| 22 | 13, 14 *(3 days old)*, 15 *(1 day old)* | 1 | 2 | – | 14 | Block 3: "take the latest Z in the channel, back off by the channel's Z-offset" **Confirm:** the offset counts from 15, which this region will not adopt for another day |
| 23 | 13, 14 *(1 day old)*, 15 *(1 day old)* | 1 | 2 | – | 13 | Block 3: "skip any Z that has not yet been out for the region's day-offset" |
| 24 | 13 *(1 day old)*, 14 *(1 day old)*, 15 *(1 day old)* | 0 | 2 | – | none | Block 3: "then walk further back past any Z that fails either filter"; stored value and alert: Q2, Q3 |
| 25 | 13, 14, 15 *(1 day old in stable-4.20; 10 days old in fast-4.20)* | 0 | 3 | – | **?** | Q6: 14 if age counts from entry into this channel, 15 if from a single release date |
| 26 | 15 | 1 | 0 | – | **?** | Q7 |
| 27 | 13, 14 | 3 | 0 | – | **?** | Q7 |
| 28 | 11, 12, 13, 15 *(14 never in the channel)* | 2 | 0 | – | **?** | Q8: 12 counting listed releases, 13 subtracting patch numbers |
| 29 | *(no releases)* | 0 | 0 | – | none | Block 3: "take the latest Z in the channel" (there is none); stored value and alert: Q2, Q3 |
| 30 | 13, 14, 15 | 1 | 0 | 13 | 14 | Hotfixes: "leaves it unchanged if the normal Default Z is already higher" |
| 31 | 13, 14, 15 | 1 | 0 | 14 | 14 | Block 3: "if `.spec.minVersion` is set and the Z selected above is below it" (14 is not below 14) |
| 32 | 13, 14, 15 | 1 | 0 | 15 | 15 | Hotfixes: "overriding the Z-offset and the day-offset's automatic aging" |
| 33 | 13, 14, 15 *(1 day old)*, 16 *(1 day old)* | 0 | 2 | 15 | 15 | Block 3: "ignoring the Z-offset and day-offset for the purpose of meeting the floor" (lowest, not newest) |
| 34 | 13, 15 *(1 day old)*, 16 *(1 day old)* | 0 | 2 | 14 | 15 | Block 3: "lowest eligible (CI-passed, non-excluded) Z at or above `minVersion`" |
| 35 | 13, 14, 15 *(excluded)*, 16 | 1 | 0 | 15 | 16 | Hotfixes: "`minVersion` must resolve to a CI-passed, non-excluded Z" **Confirm:** the floor skips the stable offset and lands on the newest release |
| 36 | 13, 14, 15 *(excluded)* | 1 | 0 | 15 | none + SRE alert | Block 3: "the channel has no valid Default Z and the controller alerts SRE" |
| 37 | 13, 14, 15 | 1 | 0 | 16 | none + SRE alert | Block 3: "the channel has no valid Default Z and the controller alerts SRE" |
| 38 | 13, 14, 15 *(CI failed)*, 16 | 3 | 0 | 15 | 16 | Block 3: "lowest eligible (CI-passed, non-excluded) Z at or above `minVersion`" |
| 39 | 13, 14, 15 *(no CI result)*, 16 | 3 | 0 | 15 | 16 | Block 3: "lowest eligible (CI-passed, non-excluded) Z at or above `minVersion`" **Confirm:** no CI result counts as not passed |
| 40 | 13, 14, 15 *(CI failed)*, 16 *(1 day old)* | 0 | 2 | 15 | **?** | Q4: without a CI filter the walk stops at 15, which is not below the floor (15); with one it reaches 14 and the floor gives 16 |
| 41 | 13 *(1 day old)*, 14 *(1 day old)*, 15 *(1 day old)* | 0 | 2 | 14 | **?** | Q9: 14 if the floor still applies, none if it does not |
| 42 | 13, 14, 15 *(excluded; was the default)* | 1 | 0 | 15 | none + SRE alert | Block 3: "rather than silently dropping below the floor" |
| 43 | 13, 14, 15, 16, 17 | 1 | 0 | 15 | 16 | Hotfixes: "Once the fleet has climbed to the new floor, normal progression resumes from there" |
| 44 | *(Cincinnati unreachable; last read 13, 14, 15; default was 14)* | 1 | 0 | – | **?** | Q10 |
| 45 | 13, 14, 15 | 1 | 0 | `4.20` *(not a full version)* | **?** | Q22 |
| 46 | 13, 14, 15 *(listed twice, with two different images)* | 0 | 0 | – | **?** | Q23 |
| 47 | 13, 14, 15 *(blocked only for upgrades from 10–12)* | 0 | 0 | – | **?** | Q24 |

### Coverage checklist

- Release state: R1 #1, #2 · R2 #3–#6, #9, #10 · R3 #7, #8 · R4 #11, #12, #42 · R5 #14, #15, #38, #40 · R6 #16, #39 · R7 #18, #22–#24, #33, #34, #41 · R8 #19 · R9 #25 · R10 #46 · R11 #47
- List shape: L1 #3, #4, #14, #16, #18 · L2 #5, #8, #23 · L3 #6, #8, #9 · L4 #10, #15, #24 · L5 #26 · L6 #28, #34 · L7 #29
- Z-offset: Z0 #1, #3, #7, #14–#21 · Z1 #2, #4–#6, #8, #22, #30 · Z2 #28, #38, #39 · Z3 #26 · Z4 #27
- Day-offset: D0 #1–#17 · D1 #18, #19, #22–#24 · D2 #20 with #21
- `minVersion`: M0 #1–#29, #44, #46, #47 · M1 #30 · M2 #31 · M3 #32 · M4 #34 · M5 #35 · M6 #36 · M7 #37 · M8 #38–#40 · M9 #33, #34 · M10 #41 · M11 #42 · M12 #43 · M13 #45
- Other: X1 #44 · X2 #13

## Part 2: Lifecycle timelines

**Illustrative config** (the numbers are illustrative; the design gives no values): `minReadyDuration` = 60s, `upgradeSuccessfulTimeout` = 45s. `MAX_CONCURRENT_UPGRADES` has a free slot unless a row says otherwise.

**Conventions**

- Time 0 is when `TargetedForUpgrade` is set. Before time 0 the cluster runs 13 and has no upgrade conditions.
- Targeted(r), Successful(r) and Soaked(r) are `TargetedForUpgrade`, `UpgradeSuccessful` and `UpgradeSuccessfulSoak` for release r. Each cell shows the newest condition of each type. Whether older ones are kept is Q12.
- Slot is `held` while the cluster counts toward `MAX_CONCURRENT_UPGRADES`.
- In the stuck and soak_stuck columns, 1 means the series is emitted for this cluster's uuid and 0 means it is not. started is `seaplane_channel_upgrades_started{channel="stable-4.20",version}`, assuming no other cluster was ever targeted at that version. When two versions are in play, cells read `14:1 15:0`; a bare value applies to every version. `–` means the controller is down and exposes nothing.
- Health is observed the instant it changes. The design reconciles every ~10 min; how changes between reconciles are seen is Q11.

### T1: Happy path

Setup: running 13; `.status.default` = 14; no pin; targeted at 14 by the default path.

| Time | Event | Conditions | Slot | stuck | soak_stuck | started | Design basis |
|---|---|---|---|---|---|---|---|
| 0s | Targeted; `.spec.release.image` set to 14 | Targeted(14) | held | 0 | 0 | 1 | Block 2: "set the `TargetedForUpgrade` condition (release and timestamp)" |
| 30s | Healthy on 14 | Targeted(14), Successful(14) | held | 0 | 0 | 1 | Block 2: "the cluster reports healthy on the new version" |
| 90s | Healthy for 60s since Successful(14) | Targeted(14), Successful(14), Soaked(14) | free | 0 | 0 | 1 | Block 2: "At this point the cluster is fully upgraded and frees its slot" |
| 7d | No change | Targeted(14), Successful(14), Soaked(14) | free | 0 | 0 | 1 | Block 4: "set once, never withdrawn" |

### T2: Stuck at the boundary, then recovers

Setup: as T1.

| Time | Event | Conditions | Slot | stuck | soak_stuck | started | Design basis |
|---|---|---|---|---|---|---|---|
| 0s | Targeted | Targeted(14) | held | 0 | 0 | 1 | Progressive Rollout: "A slot is held from the moment a cluster is targeted" |
| 44s | Not healthy on 14 | Targeted(14) | held | 0 | 0 | 1 | Block 2: "has not reported `UpgradeSuccessful` for it within `upgradeSuccessfulTimeout`" |
| 45s | Not healthy on 14 | Targeted(14) | held | **?** | 0 | 1 | Q13 |
| 46s | Not healthy on 14 | Targeted(14) | held | 1 | 0 | 1 | Block 2 diagram: "Targeted --> Stuck: upgradeSuccessfulTimeout elapsed" |
| 120s | Healthy on 14 | Targeted(14), Successful(14) | held | 0 | 0 | 1 | Block 2: "withdrawn once it succeeds" |
| 180s | Healthy for 60s | Targeted(14), Successful(14), Soaked(14) | free | 0 | 0 | 1 | Block 2: "(clock starts at `UpgradeSuccessful`)" |

### T3: Stuck, never recovers

Setup: as T1.

| Time | Event | Conditions | Slot | stuck | soak_stuck | started | Design basis |
|---|---|---|---|---|---|---|---|
| 0s | Targeted | Targeted(14) | held | 0 | 0 | 1 | Block 2: "set the `TargetedForUpgrade` condition (release and timestamp)" |
| 46s | Not healthy on 14 | Targeted(14) | held | 1 | 0 | 1 | Block 2: "has not reported `UpgradeSuccessful` for it within `upgradeSuccessfulTimeout`" |
| 7d | Still not healthy; no SRE action | Targeted(14) | held | 1 | 0 | 1 | Block 2, Remediation: "Stuck and soak-stuck clusters hold their slots" **Confirm:** only SRE action (fix in place, or pin) ever frees this slot |

### T4: Health lost once during soak

Setup: as T1.

| Time | Event | Conditions | Slot | stuck | soak_stuck | started | Design basis |
|---|---|---|---|---|---|---|---|
| 0s | Targeted | Targeted(14) | held | 0 | 0 | 1 | Block 2: "set the `TargetedForUpgrade` condition (release and timestamp)" |
| 30s | Healthy on 14 | Targeted(14), Successful(14) | held | 0 | 0 | 1 | Block 2: "(clock starts at `UpgradeSuccessful`)" |
| 45s | Loses health | Targeted(14), Successful(14) | held | 0 | 1 | 1 | Block 2: "lost health again before reaching `minReadyDuration` since that timestamp" |
| 75s | Healthy again | Targeted(14), Successful(14) | held | 0 | **?** | 1 | Q14 |
| 90s | Healthy; 60s after Successful(14), but not continuously | **?** | **?** | 0 | **?** | 1 | Q15 (soaks here under Q15 b) |
| 100s | Healthy; new soak in progress | **?** | **?** | 0 | **?** | 1 | Q14 (is soak_stuck still raised during the new soak?) |
| 135s | Healthy continuously since 75s | **?** | **?** | 0 | **?** | 1 | Q15 (soaks here under Q15 a) |

### T5: Health lost twice during soak

Setup: as T1.

| Time | Event | Conditions | Slot | stuck | soak_stuck | started | Design basis |
|---|---|---|---|---|---|---|---|
| 0s | Targeted | Targeted(14) | held | 0 | 0 | 1 | Block 2: "set the `TargetedForUpgrade` condition (release and timestamp)" |
| 30s | Healthy on 14 | Targeted(14), Successful(14) | held | 0 | 0 | 1 | Block 2: "(clock starts at `UpgradeSuccessful`)" |
| 40s | Loses health | Targeted(14), Successful(14) | held | 0 | 1 | 1 | Block 2: "lost health again before reaching `minReadyDuration` since that timestamp" |
| 50s | Healthy again | Targeted(14), Successful(14) | held | 0 | **?** | 1 | Q14 |
| 90s | Healthy since 50s | **?** | **?** | 0 | **?** | 1 | Q15 |
| 100s | Loses health again: 70s after Successful(14), 50s after recovery | **?** | **?** | 0 | **?** | 1 | Q16 |
| 110s | Healthy again | **?** | **?** | 0 | **?** | 1 | Q14, Q15 |
| 170s | Healthy continuously since 110s | **?** | **?** | 0 | **?** | 1 | Q15 |

### T6: Controller restart past the stuck timeout

Setup: as T1; the controller is down from 20s to 50s.

| Time | Event | Conditions | Slot | stuck | soak_stuck | started | Design basis |
|---|---|---|---|---|---|---|---|
| 0s | Targeted | Targeted(14) | held | 0 | 0 | 1 | Block 2: "set the `TargetedForUpgrade` condition (release and timestamp)" |
| 20s | Controller stops | Targeted(14) | held | – | – | – | Block 2: "so the count survives controller restarts" |
| 50s | Controller restarts; cluster not healthy | Targeted(14) | held | 1 | 0 | 1 | Block 2: "from the `TargetedForUpgrade`/`UpgradeSuccessful` timestamps" |
| 60s | Healthy on 14 | Targeted(14), Successful(14) | held | 0 | 0 | 1 | Block 2: "withdrawn once it succeeds" |
| 120s | Healthy for 60s | Targeted(14), Successful(14), Soaked(14) | free | 0 | 0 | 1 | Block 2: "the cluster has stayed healthy for `minReadyDuration`" |

### T7: Cluster becomes healthy while the controller is down

Setup: as T1; the controller is down from 20s to 50s; the cluster is healthy on 14 from 30s.

| Time | Event | Conditions | Slot | stuck | soak_stuck | started | Design basis |
|---|---|---|---|---|---|---|---|
| 0s | Targeted | Targeted(14) | held | 0 | 0 | 1 | Block 2: "set the `TargetedForUpgrade` condition (release and timestamp)" |
| 20s | Controller stops | Targeted(14) | held | – | – | – | Block 2: "so the count survives controller restarts" |
| 30s | Healthy on 14 (not observed) | Targeted(14) | held | – | – | – | Block 2: "so the count survives controller restarts" |
| 50s | Controller restarts; sees healthy on 14 | Targeted(14), Successful(14) | held | 0 | 0 | 1 | Block 2: "withdrawn once it succeeds" (stamped 30s or 50s: Q11) |
| 90s | Healthy | **?** | **?** | 0 | 0 | 1 | Q11 (soaked now if stamped 30s) |
| 110s | Healthy | Targeted(14), Successful(14), Soaked(14) | free | 0 | 0 | 1 | Block 2: "the cluster has stayed healthy for `minReadyDuration`" |

### T8: `.status.default` advances while in flight, then the next upgrade

Setup: running 13; `.status.default` = 14; no pin; targeted at 14 by the default path.

| Time | Event | Conditions | Slot | stuck | soak_stuck | started | Design basis |
|---|---|---|---|---|---|---|---|
| 0s | Targeted | Targeted(14) | held | 0 | 0 | 14:1 15:0 | Block 2: "set the `TargetedForUpgrade` condition (release and timestamp)" |
| 20s | `.status.default` becomes 15 | Targeted(14) | held | 0 | 0 | 14:1 15:0 | Block 2: "An in-flight cluster is skipped here even if `.status.default` has since advanced past it" |
| 30s | Healthy on 14 | Targeted(14), Successful(14) | held | 0 | 0 | 14:1 15:0 | Block 2: "the automatic path always lets a cluster finish the upgrade it was targeted for" |
| 90s | Healthy for 60s | Targeted(14), Successful(14), Soaked(14) | free | 0 | 0 | 14:1 15:0 | Block 2: "only re-evaluates it once its current attempt finishes" |
| 100s | Next reconcile, slot free: targeted at 15 (its own time 0) | Targeted(15), Successful(14), Soaked(14) | held | 0 | 0 | 14:1 15:1 | Block 2: "A cluster is eligible for a new target when it is not currently in-flight" |
| 100s | Alternative: next reconcile, region at cap | Targeted(14), Successful(14), Soaked(14) | free | 0 | 0 | 14:1 15:0 | Block 2: "Pick up a new cluster only while in-flight is under the cap" |

### T9: Target excluded in Cincinnati while in flight

Setup: running 13; releases 13, 14; Z-offset 0; `.status.default` = 14; targeted at 14 by the default path.

| Time | Event | Conditions | Slot | stuck | soak_stuck | started | Design basis |
|---|---|---|---|---|---|---|---|
| 0s | Targeted | Targeted(14) | held | 0 | 0 | 1 | Block 2: "set the `TargetedForUpgrade` condition (release and timestamp)" |
| 20s | Cincinnati excludes 14; `.status.default` becomes 13 | Targeted(14) | held | 0 | 0 | 1 | Block 2: "or a Cincinnati exclusion has invalidated its target" **Confirm:** the cluster keeps upgrading onto excluded 14 |
| 30s | Healthy on 14 | Targeted(14), Successful(14) | held | 0 | 0 | 1 | Block 2: "the cluster reports healthy on the new version" |
| 90s | Healthy for 60s | Targeted(14), Successful(14), Soaked(14) | free | 0 | 0 | 1 | Block 2: "At this point the cluster is fully upgraded and frees its slot" |
| 100s | Next reconcile: running 14, default 13 | Targeted(14), Successful(14), Soaked(14) | free | 0 | 0 | 1 | Block 2: "ahead of `.status.default` after a Cincinnati exclusion drops the default" **Confirm:** it stays on excluded 14 until the default passes 14 or SRE pins it |

### T10: Target excluded while stuck

Setup: as T9.

| Time | Event | Conditions | Slot | stuck | soak_stuck | started | Design basis |
|---|---|---|---|---|---|---|---|
| 0s | Targeted | Targeted(14) | held | 0 | 0 | 1 | Block 2: "set the `TargetedForUpgrade` condition (release and timestamp)" |
| 46s | Not healthy on 14 | Targeted(14) | held | 1 | 0 | 1 | Block 2: "has not reported `UpgradeSuccessful` for it within `upgradeSuccessfulTimeout`" |
| 60s | Cincinnati excludes 14; `.status.default` becomes 13 | Targeted(14) | held | 1 | 0 | 1 | Block 2, Remediation: "it does not by itself move an already-stuck cluster off it" |
| 300s | SRE fixes the cluster in place; healthy on 14 | Targeted(14), Successful(14) | held | 0 | 0 | 1 | Block 2, Remediation: "SRE either fixes the cluster in place until it soaks on the original target" |
| 360s | Healthy for 60s | Targeted(14), Successful(14), Soaked(14) | free | 0 | 0 | 1 | Block 2: "(clock starts at `UpgradeSuccessful`)" |

### T11: SRE pin to a newer Z while in flight

Setup: running 13; `.status.default` = 14; targeted at 14 by the default path; SRE then pins 15.

| Time | Event | Conditions | Slot | stuck | soak_stuck | started | Design basis |
|---|---|---|---|---|---|---|---|
| 0s | Targeted | Targeted(14) | held | 0 | 0 | 14:1 15:0 | Block 2: "set the `TargetedForUpgrade` condition (release and timestamp)" |
| 46s | Not healthy on 14 | Targeted(14) | held | 14:1 15:0 | 0 | 14:1 15:0 | Block 2: "has not reported `UpgradeSuccessful` for it within `upgradeSuccessfulTimeout`" |
| 60s | SRE sets `seaplane.io/pin-version: 4.20.15`; reconcile retargets | Targeted(15) | held | 0 | 0 | 14:1 15:1 | Block 2: "An SRE pin is the only thing that can move a cluster off its target"; stuck for 14 ends: "emitted while a cluster is targeted at a release" |
| 104s | Not healthy on 15 (44s after retarget) | Targeted(15) | held | 0 | 0 | 14:1 15:1 | Block 2: "within `upgradeSuccessfulTimeout` of the `TargetedForUpgrade` timestamp" |
| 120s | Healthy on 15 | Targeted(15), Successful(15) | held | 0 | 0 | 14:1 15:1 | Block 2: "the same conditions and metrics as any other upgrade" |
| 180s | Healthy for 60s | Targeted(15), Successful(15), Soaked(15) | free | 0 | 0 | 14:1 15:1 | Block 2: "At this point the cluster is fully upgraded and frees its slot" |
| 200s | Pin still set; `.status.default` still 14 | Targeted(15), Successful(15), Soaked(15) | free | 0 | 0 | 14:1 15:1 | SRE Controls: "SRE must remove the pin for future upgrades." |

### T12: SRE rollback pin to the previous running version during soak

Setup: running 13; `.status.default` = 14; targeted at 14 by the default path; SRE then pins 13 through the rollback TA.

| Time | Event | Conditions | Slot | stuck | soak_stuck | started | Design basis |
|---|---|---|---|---|---|---|---|
| 0s | Targeted | Targeted(14) | held | 0 | 0 | 13:0 14:1 | Block 2: "set the `TargetedForUpgrade` condition (release and timestamp)" |
| 30s | Healthy on 14 | Targeted(14), Successful(14) | held | 0 | 0 | 13:0 14:1 | Block 2: "the cluster reports healthy on the new version" |
| 40s | Loses health | Targeted(14), Successful(14) | held | 0 | 13:0 14:1 | 13:0 14:1 | Block 2: "lost health again before reaching `minReadyDuration` since that timestamp" |
| 60s | SRE sets `seaplane.io/pin-version: 4.20.13`; reconcile retargets | Targeted(13), Successful(14) | held | 0 | 13:0 14:**?** | 13:1 14:1 | Block 2: "Pin is the only path allowed to move a cluster backward"; soak_stuck for 14: Q17 **Confirm:** the rollback adds 1 to started for 13 |
| 90s | Healthy on 13 | Targeted(13), Successful(13) | held | 0 | 13:0 14:**?** | 13:1 14:1 | Block 2: "the same conditions and metrics as any other upgrade" |
| 150s | Healthy for 60s | Targeted(13), Successful(13), Soaked(13) | free | 0 | 13:0 14:**?** | 13:1 14:1 | Block 2: "At this point the cluster is fully upgraded and frees its slot" |
| 200s | SRE removes the pin; next reconcile, slot free: targeted at 14 again | Targeted(14), Successful(13), Soaked(13) | held | 0 | 13:0 14:**?** | 13:1 14:**?** | Block 2: "SRE removes the label to resume automatic upgrades"; soak_stuck: Q17; started for 14 is 1 or 2: Q18 |

### T13: Rollback pin before the cluster left 13

Setup: running 13; targeted at 14 by the default path; the upgrade never starts, so the cluster still runs 13; SRE pins 13.

| Time | Event | Conditions | Slot | stuck | soak_stuck | started | Design basis |
|---|---|---|---|---|---|---|---|
| 0s | Targeted | Targeted(14) | held | 0 | 0 | 13:0 14:1 | Block 2: "set the `TargetedForUpgrade` condition (release and timestamp)" |
| 46s | Still running 13; not healthy on 14 | Targeted(14) | held | 13:0 14:1 | 0 | 13:0 14:1 | Block 2: "has not reported `UpgradeSuccessful` for it within `upgradeSuccessfulTimeout`" |
| 60s | SRE sets `seaplane.io/pin-version: 4.20.13` | **?** | **?** | **?** | 0 | **?** | Q19 |
| 120s | Healthy on 13 | **?** | **?** | **?** | 0 | **?** | Q19 |

### T14: Pin label removed while in flight

Setup: running 13; `.status.default` = 14; `seaplane.io/pin-version: 4.20.15`; targeted at 15 by the pin.

| Time | Event | Conditions | Slot | stuck | soak_stuck | started | Design basis |
|---|---|---|---|---|---|---|---|
| 0s | Targeted by the pin | Targeted(15) | held | 0 | 0 | 1 | Block 2: "replaces `.status.default` as the cluster's target, regardless of what `.status.default` is" |
| 20s | SRE removes the label; the target is now `.status.default` = 14 | Targeted(15) | held | 0 | 0 | 1 | Block 2: "the automatic Default-Z path never retargets a cluster mid-upgrade" **Confirm:** removing the pin does not cancel the upgrade to 15 |
| 30s | Healthy on 15 | Targeted(15), Successful(15) | held | 0 | 0 | 1 | Block 2: "the cluster reports healthy on the new version" |
| 90s | Healthy for 60s | Targeted(15), Successful(15), Soaked(15) | free | 0 | 0 | 1 | Block 2: "At this point the cluster is fully upgraded and frees its slot" |
| 100s | Next reconcile: running 15, default 14 | Targeted(15), Successful(15), Soaked(15) | free | 0 | 0 | 1 | Block 2: "targeting via `.status.default` is never a downgrade" **Confirm:** it stays on 15, ahead of the default, until the default passes 15 |

### T15: Healthy on a version other than the target

Setup: running 13; `.status.default` = 14; targeted at 14 by the default path; the upgrade does not take and the cluster stays healthy on 13.

| Time | Event | Conditions | Slot | stuck | soak_stuck | started | Design basis |
|---|---|---|---|---|---|---|---|
| 0s | Targeted | Targeted(14) | held | 0 | 0 | 1 | Block 2: "set the `TargetedForUpgrade` condition (release and timestamp)" |
| 30s | Healthy on 13 | **?** | held | 0 | 0 | 1 | Q20 (Successful(13) recorded, or nothing) |
| 46s | Still healthy on 13 | **?** | held | 1 | 0 | 1 | Block 2: "matching the condition's release against the cluster's current target" **Confirm:** a cluster that is healthy on 13 pages as stuck for 14 |

### T16: Cluster deleted while in flight

Setup: running 13; targeted at 14 by the default path; the customer deletes the cluster while it is stuck.

| Time | Event | Conditions | Slot | stuck | soak_stuck | started | Design basis |
|---|---|---|---|---|---|---|---|
| 0s | Targeted | Targeted(14) | held | 0 | 0 | 1 | Block 2: "set the `TargetedForUpgrade` condition (release and timestamp)" |
| 46s | Not healthy on 14 | Targeted(14) | held | 1 | 0 | 1 | Block 2: "has not reported `UpgradeSuccessful` for it within `upgradeSuccessfulTimeout`" |
| 60s | Deletion requested; the Cluster still exists while cleanup runs | Targeted(14) | **?** | **?** | 0 | 1 | Q21 |
| 120s | Cluster gone | – | free | 0 | 0 | 1 | Block 2: "emits or withholds the metric fresh every loop"; started: "is never removed" |
| 150s | Controller restarts | – | free | 0 | 0 | **?** | Q18 |

### T17: Upgrades disabled while in flight

Setup: running 13; `.status.default` = 14; no pin; targeted at 14 by the default path. The disable-upgrades feature gate is then set on the cluster.

| Time | Event | Conditions | Slot | stuck | soak_stuck | started | Design basis |
|---|---|---|---|---|---|---|---|
| 0s | Targeted | Targeted(14) | held | 0 | 0 | 14:1 15:0 | Block 2: "set the `TargetedForUpgrade` condition (release and timestamp)" |
| 20s | Upgrades disabled for the cluster | Targeted(14) | **?** | 0 | 0 | 14:1 15:0 | Q25 |
| 30s | Healthy on 14 | **?** | **?** | 0 | 0 | 14:1 15:0 | Q25 |
| 90s | Healthy for 60s | **?** | **?** | 0 | 0 | 14:1 15:0 | Q25 |
| 100s | `.status.default` becomes 15 | **?** (no Targeted(15)) | **?** | 0 | 0 | 14:1 15:0 | Block 1: "if set, the upgrade controller does not upgrade the cluster" |

### T18: The same release targeted twice

Setup: running 13; `.status.default` = 14; targeted at 14 by the default path. During a healthy soak, SRE pins 13 through the rollback TA, then changes the pin back to 14 before the rollback starts.

| Time | Event | Conditions | Slot | stuck | soak_stuck | started | Design basis |
|---|---|---|---|---|---|---|---|
| 0s | Targeted | Targeted(14) | held | 0 | 0 | 13:0 14:1 | Block 2: "set the `TargetedForUpgrade` condition (release and timestamp)" |
| 30s | Healthy on 14 | Targeted(14), Successful(14) | held | 0 | 0 | 13:0 14:1 | Block 2: "the cluster reports healthy on the new version" |
| 40s | SRE pins 13; reconcile retargets | Targeted(13), Successful(14) | held | 0 | 0 | 13:1 14:1 | Block 2: "Pin is the only path allowed to move a cluster backward" |
| 45s | SRE changes the pin to 14; reconcile retargets; still healthy on 14 | Targeted(14), Successful(14) | held | 0 | 0 | 13:1 14:**?** | Block 2: "matching the condition's release against the cluster's current target"; Q26; started: Q18 |
| 90s | Healthy on 14 since 30s; 60s after the Successful(14) of 30s | **?** | **?** | 0 | 0 | 13:1 14:**?** | Q26 (soaks here under Q26 a) |
| 105s | Healthy for 60s since the retarget at 45s | **?** | **?** | 0 | 0 | 13:1 14:**?** | Q26 (soaks here under Q26 b) |

## Part 3: Invariants

| # | Invariant | Design basis |
|---|---|---|
| I1 | The number of in-flight clusters in a region never exceeds `MAX_CONCURRENT_UPGRADES`, pin-driven upgrades included. | Block 2: "caps in-flight upgrades, pin-driven or automatic alike" |
| I2 | A cluster is in flight exactly when it has Targeted(r) and no Soaked(r) for the same r. | Block 2: "until its `UpgradeSuccessfulSoak` condition matches that same recorded release" |
| I3 | Only Soaked(r) for the recorded target frees a slot; no timeout does (deletion: Q21). | Progressive Rollout: "A slot is held from the moment a cluster is targeted until it has fully soaked" |
| I4 | Unless a pin is set or changed, an in-flight cluster's recorded target never changes, whatever happens to `.status.default` or Cincinnati. | Block 2: "the automatic Default-Z path never retargets a cluster mid-upgrade" |
| I5 | A cluster with no pin is never targeted at a release below the one it runs. | Block 2: "targeting via `.status.default` is never a downgrade" |
| I6 | For one cluster and release, stuck and soak_stuck are never emitted together: stuck requires no Successful(r), soak_stuck requires it. | Block 2: "has not reported `UpgradeSuccessful` for it"; "has reported `UpgradeSuccessful` for a release" |
| I7 | `started{channel,version}` never decreases (mechanism: Q18). | Block 4: "set once, never withdrawn" |
| I8 | stuck and soak_stuck depend only on current conditions, timestamps and health, so a controller restart never changes them. | Block 2: "not independent state the controller sets and must remember to unset" |
| I9 | `.status.default` depends only on current inputs, never on its previous value. | Block 3: "Default Z computation re-runs from scratch every reconcile" |
| I10 | `.status.default` is never a release excluded in Cincinnati; when none qualifies there is no default (stored value: Q2). | Default Z: "have no platform-specific risks declared against it in Cincinnati" |
| I11 | `.status.default` has always passed CI, or there is no default (whether the normal walk checks CI: Q4). | Default Z: "the chosen Z must have passed ROSA V2 CI" |
| I12 | With `minVersion` set, `.status.default` is at or above it, or there is no default and SRE is alerted. | Block 3: "rather than silently dropping below the floor" |
| I13 | Without `minVersion`, `.status.default` is never newer than the release the Z-offset lands on. | Block 3: "then walk further back past any Z that fails either filter" |
| I14 | Without `minVersion`, `.status.default` is never younger than the region's day-offset. | Block 3: "skip any Z that has not yet been out for the region's day-offset" |
| I15 | With the same releases, exclusions, CI results, Z-offset and floor, a region with a larger day-offset never has a newer default than a region with a smaller one. | Cross-Region Promotion: "only treats a given Z as its Default Z once that Z has been released" |
| I16 | The SLO breach alert never changes `.status.default` and never writes an exclusion. | Block 3: "The controller takes no automatic action on `.status.default`" |

## Part 4: Open questions

**Q1. Does the Z-offset count from the newest release in the channel, or from the newest non-excluded one?** Rows: #4.
- Candidates: (a) Newest in the channel, excluded or not: #4 = 14. (b) Newest non-excluded: #4 = 13.
- Quotes: Block 3 "take the latest Z in the channel, back off by the channel's Z-offset"; Default Z "how many Z's back from the latest available Z"; SRE Controls "a blocked z-release is unavailable for installation and as an upgrade target".

**Q2. When there is no valid Default Z, what does `.status.default` hold?** Rows: #9, #10, #24, #29, #36, #37, #42; also #15, #41 under some answers.
- Candidates: (a) It is cleared, and the default path targets no cluster until a valid Z appears. (b) It keeps its previous value, so clusters can keep being driven to a release that is now excluded or below the floor.
- Quotes: Block 3 "the channel has no valid Default Z and the controller alerts SRE"; Block 6 "`.status.default` has no eligible target left"; Block 2 "cannot be resolved to a valid release image for a period of time".

**Q3. Without a floor, does a channel with no valid default alert anyone?** Rows: #9, #10, #24, #29.
- Candidates: (a) Yes, the same SRE alert as the floor case. (b) Only the per-cluster Block 2 alert for a target that cannot be resolved. (c) Only the EOL escalation as `eolDate` nears.
- Quotes: Block 3 "the controller alerts SRE" (floor case only); Block 2 "cannot be resolved to a valid release image for a period of time"; Block 6 "the EOL controller must escalate to SRE".

**Q4. Does the normal walk skip releases that have not passed CI?** Rows: #14, #15, #16, #40.
- Candidates: (a) Yes, CI is a third filter: #14 = 14, #15 = none, #40 = 16. (b) No; a CI failure affects the default only after SRE records a Cincinnati exclusion: #14 = 15, #15 = 15, #40 = 15. (c) Every release in a fast, stable or eus channel is taken as CI-passed, so the walk has no CI input.
- Quotes: Default Z "the chosen Z must have passed ROSA V2 CI"; Block 3 "then walk further back past any Z that fails either filter"; SRE Controls "A release fails CI, or progressive upgrades start failing"; Testing Requirements "CI testing will not run on fast, stable or eus channels".

**Q5. Where does the per-release CI result come from, and does no result count as not passed?** Rows: #16 (#39 takes the floor path's "CI-passed" wording to mean not passed).
- Candidates: (a) A per-release CI source such as sippy; no result means not passed. (b) No result means passed, because releases are vetted before they reach the channel.
- Quotes: Block 3 "Query Cincinnati (and sippy for nightlies) for new-Z discovery"; Block 3 "lowest eligible (CI-passed, non-excluded) Z at or above `minVersion`".

**Q6. Is the day-offset measured from when the Z entered this channel, or from a single release date? Where does that date come from?** Rows: #25.
- Candidates: (a) Entry into this channel (stable-4.20 here), as Cincinnati reports it: #25 = 14. (b) One release date per Z, whatever the channel: #25 = 15.
- Quotes: Cross-Region Promotion "released (out in the channel)"; Block 3 "measured from the Z's release date".

**Q7. What happens when the Z-offset reaches past the oldest release?** Rows: #26, #27.
- Candidates: (a) No valid default (then Q2, Q3). (b) Clamp to the oldest release: #26 = 15, #27 = 13.
- Quotes: Block 3 "take the latest Z in the channel, back off by the channel's Z-offset"; Default Z "how many Z's back from the latest available Z the channel's Default Z sits".

**Q8. Does the Z-offset count listed releases or patch numbers?** Rows: #28.
- Candidates: (a) Listed releases: two back from 15 in 11, 12, 13, 15 is 12. (b) Patch numbers: 15 − 2 = 13, walking back if that patch is not listed.
- Quotes: Default Z "stable/eus at 1 (latest minus one)"; Block 3 "back off by the channel's Z-offset".

**Q9. Does the floor apply when the normal walk found no Z?** Rows: #41.
- Candidates: (a) Yes: #41 = 14. (b) No: there is no normal default, so there is no valid default (then Q2, Q3).
- Quotes: Block 3 "if `.spec.minVersion` is set and the Z selected above is below it"; Hotfixes "raises `.status.default` to the lowest eligible Z at or above `minVersion`".

**Q10. What happens to `.status.default` while Cincinnati is unreachable?** Rows: #44.
- Candidates: (a) Keep the last value until Cincinnati answers. (b) Treat it as no valid default (Q2). (c) Keep the last value and alert after some period.
- Quotes: Block 3 "Default Z computation re-runs from scratch every reconcile"; Block 3 "Cincinnati is the only exclusion store".

**Q11. How does the controller see health changes between reconciles, and which time does it record?** Rows: T7@50s, T7@90s; every Part 2 row assumes instant observation.
- Candidates: (a) Health is sampled once per reconcile and stamped with the observation time, so dips between reconciles are missed (T7: Successful at 50s). (b) The controller reads the cluster's own health transitions and their times (T7: Successful at 30s; dips are seen). (c) Each health change triggers an immediate reconcile.
- Quotes: Block 2 "Reconcile loop (every ~10 min):"; Block 2 "from the `TargetedForUpgrade`/`UpgradeSuccessful` timestamps"; Block 2 "the cluster has stayed healthy for `minReadyDuration`".

**Q12. Is there one condition of each type, overwritten by each upgrade, or one per type per release?** Rows: T8@100s, T11@60s, T12@60s onward.
- Candidates: (a) One per type, overwritten; the Risks row is stale. (b) One per type per release, kept until a cleanup exists. If so, which two of the three types does the Risks row mean?
- Quotes: Block 2 "the release the cluster last reported healthy on"; Block 2 "no destructive reset on retarget"; Risks "each cluster gains two .status.conditions with no cleanup".

**Q13. Is a cluster stuck at exactly `upgradeSuccessfulTimeout`?** Rows: T2@45s.
- Candidates: (a) Yes: stuck when elapsed ≥ timeout. (b) No: only when elapsed > timeout. The soak rows (for example T1@90s) assume equality is enough, from "has stayed healthy for"; confirm both use the same comparison.
- Quotes: Block 2 "has not reported `UpgradeSuccessful` for it within `upgradeSuccessfulTimeout`"; Block 2 diagram "Targeted --> Stuck: upgradeSuccessfulTimeout elapsed".

**Q14. Is soak_stuck withdrawn when health returns, or only at soak?** Rows: T4@75s, T4@100s, T5@50s onward.
- Candidates: (a) Only at soak, so it stays raised through the new soak. (b) When health returns, and it is raised again on the next loss.
- Quotes: Block 2 "withdrawn once it soaks"; Block 4 "withdrawn on soak"; Risks "while `stuck`/`soak_stuck` are withdrawn once a cluster recovers".

**Q15. After health is lost and regained during soak, when does the soak clock restart?** Rows: T4@90s, T4@135s, T5@90s onward.
- Candidates: (a) At each recovery: T4 soaks at 135s, T5 at 170s. If this works by re-stamping `UpgradeSuccessful`, stuck's timeout check then sees a success later than 45s. (b) Never: the cluster soaks at the first check at least 60s after the first Successful at which it is healthy, so T4 and T5 soak at 90s. (c) Once health has been lost the cluster cannot soak automatically; SRE must act.
- Quotes: Progressive Rollout "stay healthy for `minReadyDuration` after it first reports healthy on the new version"; Block 2 "(clock starts at `UpgradeSuccessful`)"; Block 2 diagram "SoakStuck --> Soaked: recovers and sustains".

**Q16. Is a health loss more than `minReadyDuration` after the first Successful, but before soak, a soak_stuck?** Rows: T5@100s.
- Candidates: (a) Yes; measure from the latest recovery. (b) No; only losses within 60s of the first Successful count, so the cluster is neither soaked nor flagged. (c) Moot if Q14 is (a), because soak_stuck is still raised from the first loss.
- Quotes: Block 2 "lost health again before reaching `minReadyDuration` since that timestamp"; Block 4 "health is lost again before `minReadyDuration` since that timestamp".

**Q17. When a pin retargets a soak-stuck cluster, is soak_stuck for the old release withdrawn?** Rows: T12@60s onward.
- Candidates: (a) Yes, when the target changes. (b) No; it stays until Soaked(14), which never comes. (c) It is withdrawn when the cluster soaks on the new target.
- Quotes: Block 2 "emitted while a cluster is targeted at a release" (stuck only); Block 2 "without yet reaching `UpgradeSuccessfulSoak`; withdrawn once it soaks"; Block 2 "matching the condition's release against the cluster's current target".

**Q18. Is `started` a persisted count or recomputed from conditions, and does re-targeting the same release count again?** Rows: T12@200s, T16@150s.
- Candidates: (a) A persisted counter, +1 per targeting: it survives restarts and deletion, and T12@200s = 2. (b) Persisted, +1 per distinct cluster and release: T12@200s = 1. (c) Recomputed from the conditions present, so after a restart it drops once the condition is gone (T16@150s = 0), which conflicts with never removed.
- Quotes: Block 2 "is emitted from the presence of this condition and is never removed"; Risks "`targeted` is never withdrawn (lifetime count for the version)"; Block 4 "set once, never withdrawn".

**Q19. What happens when SRE pins a cluster to the version it is still running?** Rows: T13@60s, T13@120s.
- Candidates: (a) Targeted(13) is set. The cluster is already healthy on 13, so Successful(13) follows, then Soaked(13), and the slot frees. (b) No new target, because the version equals the target. Targeted(14) stays, and the cluster stays in flight and stuck for 14. Also: during an upgrade, is the cluster's version the actual or the desired one?
- Quotes: Block 2 "its version differs from this target"; Block 2 "An SRE pin is the only thing that can move a cluster off its target"; Block 2 "until its `UpgradeSuccessfulSoak` condition matches that same recorded release".

**Q20. Is `UpgradeSuccessful` written when the cluster is healthy on a release that is not its target?** Rows: T15@30s, T15@46s.
- Candidates: (a) No, it is written only for the target. (b) Yes, it records Successful(13). That does not match target 14, so stuck still fires.
- Quotes: Block 2 "the cluster reports healthy on the new version"; Block 2 "the release the cluster last reported healthy on".

**Q21. Does a cluster that is being deleted keep its slot and its stuck series?** Rows: T16@60s.
- Candidates: (a) Both end when deletion is requested. (b) Both last until the Cluster is gone. (c) The slot frees at the request; stuck lasts until the Cluster is gone.
- Quotes: Block 2 "A cluster counts as in-flight from the moment its `TargetedForUpgrade` condition is set"; Block 2 "emits or withholds the metric fresh every loop".

**Q22. What happens when `minVersion` is not a valid version?** Rows: #45.
- Candidates: (a) Ignore it, as if unset: #45 = 14. (b) No valid default, and alert SRE as for an unmet floor. (c) Reject the GitOps change before it reaches the region.
- Quotes: Block 1 "Empty or unset means no floor."; Block 3 "all GitOps-delivered".

**Q23. What happens when Cincinnati lists one version with two different images?** Rows: #46.
- Candidates: (a) The version is ineligible until the conflict is resolved: #46 = 14. (b) Use the image that passed CI, if CI results are per image. (c) The channel has no valid default, and SRE is alerted.
- Also: does a version listed twice take one Z-offset position or two?
- Quotes: Block 1 "the Default Z (version and release image)"; Block 1 "the Channel controller resolves the image from Cincinnati and sets it".

**Q24. Is a release excluded when a `blocked-edges` entry blocks it only for upgrades from some versions?** Rows: #47.
- Candidates: (a) Any entry that blocks edges into 15 excludes 15 from the whole channel: #47 = 14. (b) Only an entry whose `from` matches every version excludes it: #47 = 15. (c) Exclusions come from somewhere other than edge entries. If so, where?
- Quotes: Terminology "Excluding a version via a Cincinnati `blocked-edges` entry with a regex match on `from`"; Negative "blocks the Z for every cluster on that version"; Block 3 "No edge data is needed here or anywhere".
- These passages disagree. Exclusions are written as edge entries, yet Block 3 says Default Z needs no edge data.

**Q25. Does disabling upgrades affect an upgrade that is already in flight?** Rows: T17@20s onward.
- Candidates: (a) No. The attempt finishes normally (T17 soaks at 90s) and only new targets stop. (b) Disabling abandons the attempt at once: the slot is freed and nothing more is recorded for 14. (c) The attempt freezes, with the slot and conditions held until upgrades are re-enabled.
- Quotes: Block 1 "if set, the upgrade controller does not upgrade the cluster"; Block 2 "the automatic path always lets a cluster finish the upgrade it was targeted for".

**Q26. When a cluster is targeted again at a release it already has `UpgradeSuccessful` for, does that condition count for the new attempt?** Rows: T18@45s onward.
- Candidates: (a) Yes. Conditions match by release only, so the cluster soaks 60s after the earlier Successful(14) (T18 soaks at 90s). (b) No. A condition counts only if it is newer than the latest Targeted, so the new attempt records its own Successful (T18 soaks at 105s).
- Under Q12 (b), the same applies to an old `UpgradeSuccessfulSoak`. A cluster re-targeted at a release it once soaked on would count as not in flight straight away (see I2).
- Quotes: Block 2 "matching the condition's release against the cluster's current target"; Block 2 "no destructive reset on retarget"; Block 2 "until its `UpgradeSuccessfulSoak` condition matches that same recorded release".

## Later

These decisions get their own parts once the pilot format is settled. The questions below were already known; they come from the retired rules model and the first review.

- **Channel discovery:** when two GitOps rules match the same channel, which one sets its Z-offset and feature gates?
- **Install admission:**
  - When an entitled install supplies both a raw image and a pin, which wins?
  - Is a channel mandatory at install? The raw image override must stay "never reachable by external customers", including for a cluster created without a channel.
- **Channel-change admission:**
  - Can a customer change channels while an upgrade is in flight?
  - Can a same-minor switch leave a cluster on a channel with no default? What if the EUS intermediate default disappears between legs?
  - The Y+1 check "the Default Z on the new Y has a defined platform-specific risk" can never be true, because Default Z computation already skips risky Zs. Does it mean *the new channel has no Default Z*?
  - The EUS intermediate channel is written as `x.y+1-<channelgroup>`, but EUS channels exist only for even minors. Which channel is the intermediate?
- **SRE controls:**
  - Which customer gates may an approved channel override bypass?
  - For the rollback TA, is "the cluster's current version" the running version or the in-flight target? Pinning back to the running version mid-upgrade reverses a partly applied rollout without the extra approval.
- **Choosing a target (cluster not in flight):** is an unhealthy or degraded cluster targeted? Limited Support clusters are not exempt. If unhealthy clusters are skipped, what reports them?
- **Ordering among clusters:**
  - How is lag measured across minors?
  - Where do pin-driven upgrades rank against automatic ones? A cluster-specific hotfix pin should not wait for the whole rollout.
  - Which cluster wins a tie for the last slot?
- **CI:**
  - How old may CI evidence be?
  - What happens when the fleet gains a new running or pinned version before publication?
  - Should accepted nightlies also test sources from the prior minor?
- **EOL:**
  - How does a missed notice deadline change the forced migration?
  - Can a cluster on a newer, tested release migrate after the dying channel's default falls back below it?
- **SLO breach alert:** does it fire as soon as the threshold is crossed, or after a hold?
