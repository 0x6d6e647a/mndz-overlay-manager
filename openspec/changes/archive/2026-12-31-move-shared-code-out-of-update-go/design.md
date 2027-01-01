# Design

## Context

See `proposal.md` for the motivation. Counts are from commit `e7d9de0`.

| Module | Importers in `src` | Importers in `test` | What is shared |
|---|---|---|---|
| `Update.Go.Lanes` (490 lines) | 14 | 23 | everything |
| `Update.Go.Plan` (146 lines) | 12 | 6 | everything |
| `Update.Go.Version` | 8 | 1 | `compareGoVersions`, `parseGoVersionToken` |
| `Update.Go.Vendor` | 9 | 7 | `versionTag`, `githubCloneUrl` |
| `Update.Go.ModFetch` | 2 | 8 | nothing |

Facts that shape the approach:

- `Update.Go.Plan` is three things in one file. Eight of its 12 importers want only `isLivePackageVersion` or `newestFirst`. Three want the progress hooks and `localNonLivePVs`. Only `Update.Deps.Plan` uses the passed-over versions and `finishPlan`.
- Every module that uses the progress hooks, in `src` and in `test`, already imports `Update.Deps.Plan`.
- `glp` stands for `GoLanePlan`, which `190cb97` renamed to `RuntimeLanePlan`. The other records use the initials of their current type (`lt`, `vc`, `pe`, `gl`).
- The check cache writes its JSON keys by hand, so a renamed field changes nothing on disk by itself. The reader takes `go_req` as optional, so a plan would silently lose its requirement if writer and reader disagreed on the key. No test names the key, and the plans that `test/Test/CheckCache.hs` stores have no lanes.

## Goals / Non-Goals

**Goals:**

- Outside `src/Update/Go`, only code that does Go work imports `Update.Go.*`. That is five imports: `Update.Go.Vendor` in `Update.Apply.Env`, `Update.Apply.Materialize` and `Update.Spine`, and `Update.Go.ModFetch` in `Update.Apply.Materialize` and `Update.Deps.Plan`.
- One hard cut. No module or name stays behind as an alias.

**Non-Goals:**

- Rewriting moved code. A moved function keeps its body, apart from the renamed names in it.
- Removing the Go defaults of `laneLabel` and `planFromTargets`. Only the Go path and tests use them.
- Merging the three small copies of `stripRev`.

## Decisions

### D1: Where the shared code goes

| Code | New place | Why there |
|---|---|---|
| `Update.Go.Lanes`, whole | `Update.Runtime.Lanes` | Beside `Update.Runtime.Ceilings`, which it builds on. Same word as the `runtime-lanes` capability and `RuntimeLanePlan` |
| `isLivePackageVersion`, `newestFirst` | `Overlay.Version` | They are rules about one or two versions and need nothing else |
| `localNonLivePVs` | `Update.EbuildSelection` | It takes ebuilds, and that module already selects the non-live ones |
| `PlanProgress`, `noopPlanProgress` | `Update.Deps.Plan`, exported | All users import it already |
| `PassedOver`, `passUnreleased`, `passUnreadable`, `finishPlan` | `Update.Deps.Plan`, private | It is the only user |
| `compareGoVersions`, `parseGoVersionToken` | `Update.Runtime.Version`, new | npm, Bun, Cargo, the lanes, the image floors and the engines parser use them |
| `versionTag`, `githubCloneUrl` | `Update.GitHub` | They describe a GitHub repository, not a vendor archive |

A walk over the imports finds no cycle for any of these moves.

*Alternatives:*

- Split the lanes module into lanes and plan result: 12 of 14 importers need the plan part, and only `Smoke.Plan` would import less.
- Keep `Update.Go.Plan` whole under a new name such as `Update.Deps.Progress`: the name would be wrong for the eight importers that ask about versions.
- Keep the rest of it in a module of its own: `finishPlan` and the passed-over versions are not progress, and only the planner uses them. `Update.Deps.Plan` grows from 959 to about 1,050 lines instead.

`Update.Runtime.Version` goes under `exposed-modules`, because a test imports it. `Update.EbuildSelection` stays under `other-modules`.

### D2: New names

| Old | New |
|---|---|
| `ltGoReq` | `ltRuntimeReq` |
| `vcGoReq` | `vcRuntimeReq` |
| `goReqMeetsCeiling` | `runtimeReqMeetsCeiling` |
| `compareGoVersions` | `compareRuntimeVersions` |
| `parseGoVersionToken` | `parseRuntimeVersion` |
| prefix `glp` (`glpLanes`, …) | prefix `rlp` (`rlpLanes`, …) |

`Update.Adequacy` already calls the value `plannedRuntimeReq`. No name in `src`, `app` or `test` starts with `rlp` today. Local names such as `goReq` and `goCeiling` in the lanes module follow.

`parseRuntimeVersion` still accepts a leading `go` and drops a suffix such as `-X:nodwarf5`. Its comment says so.

The other moved names stay. Four comments that describe an older state get corrected: the ones on `PlanProgress`, `ppOnListDone`, `ppOnProbeDone` and on the lane pattern synonyms.

### D3: The stored key and the cache version

The key `go_req` becomes `runtime_req`, next to the existing `runtime_atom`, and `checkCacheVersion` goes from 2 to 3. The comment on the version says why. The existing check on the version then ignores old files, so the reader needs no fallback for the old key.

Two tests cover this:

- A plan with a lane that has a requirement comes back equal from the file, and the file contains `runtime_req`.
- The existing test for version 1 runs for versions 1, 2 and 4.

*Alternatives:* keep the key `go_req`, which leaves one old name on disk; or read both keys, which keeps code for files that live five minutes.

### D4: Copies that go away

- `isLiveInventory` in `Update.EbuildSelection` has the same three equations as `isLivePackageVersion`.
- `versionsFromTags` in `Update.GitHub` has its own `newestFirst`. It sorts only numeric versions, and for those the shared one gives the same order, ties included.

### D5: Places that keep the old names

- `test/Test/TestOnlyCode.hs` and `test/fixtures/test-only-code/957d533.tsv` record the names of that commit. A search and replace must skip them.
- Archived changes.

`.config/stan.toml` names `Update.Go.Lanes` in a comment about strict fields, and the comment follows the module. The `StrictData` pragma moves with the file.

## Risks / Trade-offs

- [Old HIE files of the removed modules stay in the release build tree, and weeder, stan and the test-only code check would read them] → `just clean release` once before the gate, as `CONTRIBUTING.md` says.
- [A replacement hits something it should not, such as the recorded data] → Replace whole words only, in `*.hs` files, and check `git diff --stat` for the files in D5.
- [A mechanical change this wide hides a real one] → Move first and rename afterwards, in separate task groups. At the end, compare what the old and the new program print and store for the whole overlay.
- [The list of coverage changes shows moved modules as new and removed] → Only a report. No floor is tied to a module name that changes.

## Migration Plan

Nothing to do for the operator. The first run replaces the cache file (D3). To roll back, revert the commit; the older program then ignores the file of version 3 in the same way.
