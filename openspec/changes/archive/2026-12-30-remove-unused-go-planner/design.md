# Design

## Context

See `proposal.md` for the motivation. This describes the code as of `957d533`.

```
app/Main.hs --> planDepsPackageWithProgressDonor --> planGo, planNpm, ... --> planWith       (shared walk)
                                                 --> planUv, planPdm      --> planPythonTags (Python walk)

tests ------->  planGoPackage* --> discoverCeilingsCached, buildVersionCandidatesWithProgress (old Go walk)
```

- Weeder, run on the library and the program without the tests, reports the old walk as unreachable. With the tests it reports nothing.
- `toGoPlanOps` is reachable, because `src/Update/Spine.hs` stores its result as `aePlanOps`. Nothing reads that field.
- Of the 28 places in the tests that build a `PlanOps`, 25 do it only because `mkTestApplyEnv` takes one, and it copies the fields into a `DepsPlanOps`.

## Goals / Non-Goals

**Goals:**

- One planner for Go, and tests that fail when it breaks.
- No limit that has no effect.

**Non-Goals:**

- A change to what is planned, requested or printed.
- Tidying the other functions that only tests use. Apart from the apply path there are 92, and the longest has 14 lines.

## Decisions

### D1: What goes and what stays

| File | Goes | Stays |
|---|---|---|
| `src/Update/Go/Plan.hs` | `PlanOps`, `discoverCeilingsCached`, `planGoPackage`, `planGoPackageWithProgress`, `planGoPackageWithLocalsProgress`, `allCeilingedLanesFilled`, `buildVersionCandidatesWithProgress` | `PlanProgress`, `noopPlanProgress`, `PassedOver`, `passUnreleased`, `passUnreadable`, `finishPlan`, `newestFirst`, `localNonLivePVs`, `isLivePackageVersion` |
| `src/Update/Deps/Plan.hs` | `toGoPlanOps` | its own `discoverCeilingsCached` and `allCeilingedLanesFilled` |
| `src/Update/Go/Lanes.hs` | `planFromTargetsWithAtom`; `planFromTargets` calls `planFromTargetsWithAtomFor []` directly | the rest |
| `src/Update/Apply/Env.hs`, `src/Update/Spine.hs` | `aePlanOps` | `aeDepsPlanOps` |

`noopPlanProgress` is used only by tests, but many tests of the real planner need it.

### D2: The work slots go

`WorkBudget`, `newWorkBudget`, `workBudgetWithMetrics`, `withWorkSlot`, `workBudgetCapacity`, `dpoWorkBudget` and `slottedReleases` go. `productionDepsPlanOps` and `productionDepsPlanOpsWithLatch` lose their net jobs argument, which had no other use. They have 2 callers in `app/Main.hs` and 13 in the tests.

Why nothing changes:

- A walk is sequential. It holds a slot for a listing, for one version read or for one release lookup, never for two at a time.
- `mapConcurrentlyKind "net"` lets at most N packages plan at once, and there are 2N slots.
- `prepare` during `update` does not plan again.

The recorded runs agree: 7,656 waits in 160 runs, and one run with a wait above 5 ms. That one took 48.6 ms with 8 packages and 16 slots, so the limit cannot have caused it.

Alternatives:

- **Correct the spec and keep the slots.** That describes and tests something without an effect.
- **Add the missing slot for Go ceiling discovery.** No effect either. Discovery reads a few local files, once per run.

### D3: Metrics format 4

`schemaVersion` goes to 4. The number went to 2 when fields moved and to 3 when `completed` changed its meaning. The spec said only that additions keep it, so it now also says that a removal raises it.

`README.md` names the number in three places: the header is now `schema` 4, the outcome meanings hold from 3 on, and a new sentence says that waits of kind `work` end with 4. Three lines of `test/Test/Metrics.hs` expect 3.

### D4: The seven tests in `test/Test/Lanes.hs`

| Test | Becomes |
|---|---|
| `testCeilingsIgnoreHostTree`, `testGoPlanIntegrationMocked` | one test: a Gentoo tree with `go` 1.26.3 (stable), 1.26.5 (testing) and 9999, an empty ceiling cache, and versions that need 1.30.0, 1.26.5 and 1.26.3. It checks the planned versions, their `KEYWORDS`, and the cached ceiling. |
| `testGoModProbeEarlyExitPlainOlder` | the same test on the real planner. It checks which `go.mod` files are read. |
| `testGoPlanProgressCoarseSteps` | the same test on the real planner. It checks the order of the steps. |
| `testGoModProbeEarlyExitMatchesFullProbe` | the property of D5 |
| `testGoModProbeEarlyExitTipFillsAll` | deleted. "newest fills every lane with one lookup" and "a local version that is not needed is not read" in `test/Test/UpstreamTag.hs` check it on the real walks. |
| `testGoModProbeEarlyExitSkipsUnparseableTip` | deleted. "unreadable versions are passed over" there and "go.mod, no go line" in `test/Test/FailedFetch.hs` check it. |

The first of them wrote a second "host" tree but never gave it to the planner, so it could not fail for the reason in its name. The new test drops that tree.

The real planner refuses to plan without a local version, so each moved test puts the oldest listed version in the overlay.

Also deleted, because the same cases run on the real planner beside them:

- the "Go walk" row of `test/Test/UpstreamTag.hs`
- the "go.mod (Go planner)" row and its examples in `test/Test/FailedFetch.hs`
- `testWorkBudgetBound` in `test/Test/CLI.hs`
- the unused `_goView` line in `test/Test/CheckPlan.hs`, which only made `toGoPlanOps` look tested

### D5: A property for stopping early

It goes into a `Properties` group in `test/Test/UpstreamTag.hs`, once for each remaining row: the shared walk, Uv and Pdm. Together they cover both rules for when to stop.

- **Input:** up to eight versions, each with a random `Need` (`Any`, `Testing`, `Future` or `Unread`). The oldest one is in the overlay and is never `Unread`, because an unreadable overlay version fails the plan.
- **Expected plan:** the newest `Any` for the stable lanes and the newest `Any` or `Testing` for the testing lanes. When neither exists, `PlanZeroPlannedPVs`.
- **Expected reads:** newest first, up to the version that fills the last lane, or all of them.
- **Coverage labels:** the walk stops before the last version, the two lanes get different versions, and nothing can be planned.

The expected plan is a small model in the test, not a call to `selectAllLaneTargets`. A fault in the selection would otherwise be on both sides.

`runWalkNeeds` opens its store with `scratchStore`, which leaves a directory behind until the test run ends. The property would leave 3,000 of them, and `just properties` 300,000. So the store moves into the temporary directory that the function already creates and removes for each run. The 44 walk tests take 0.02 seconds together today, so 3,000 cases should cost a few seconds.

The ceilings are fixed. What decides a plan is which lanes a version fits, and `Need` varies exactly that.

Alternatives:

- **Go only.** The Python walk has its own rule for when to stop, and only single examples check it.
- **Random ceilings too.** Another way to vary the same thing, and the setup would have to build a Gentoo tree for each case.

### D6: Test setup

`test/Test/Support.hs` gets `offlineDepsPlanOps :: IO DepsPlanOps`: the production operations over an HTTP function that always fails, with every version released, and the same "unused" answers for listings and `go.mod` that the tests spell out today.

`mkTestApplyEnv` takes a `DepsPlanOps -> DepsPlanOps` instead of a `PlanOps` and applies it to that value:

- 8 of its 27 calls pass a function that sets `dpoFetchGoMod`.
- The other 19 pass `id`. One of them is in `mkMatEnv` in `test/Test/Materialize.hs`, which replaces the whole record afterwards.

A test that forgets to fake a request now fails with that message. Today such a request would go to the network.

The tests of D4 start from `offlineDepsPlanOps` as well.

Alternative: **keep `PlanOps` as a record in the tests.** Fewer edits, but the second record and its translation would stay.

### D7: Documents

- `CONTRIBUTING.md` and the comment in `.config/stan.toml` name `PlanOps`. They get `DepsPlanOps`. So do the comments in `test/Main.hs`, `test/Test/Apply.hs`, `test/Test/Progress.hs` and `test/Test/Lanes.hs`.
- The Purpose of `openspec/specs/cli-concurrency/spec.md` mentions the budget. A delta cannot change a Purpose, so it is edited directly.

## Risks / Trade-offs

- [A later planner that reads versions in parallel would have no limit] → It has to bring its own. `go-tree-lanes` says that one plan reads one version at a time, so such a change cannot miss it.
- [A deleted test checked something its replacement does not] → D4 names the replacement for each. The tasks break the real planner on purpose and confirm that the new tests fail.
- [The property finds a real fault in a walk] → Report it and let the operator decide whether to fix it in this change. Do not adjust the model until it passes.
- [Coverage drops] → Not expected. Calculated from the data of the last gate, expressions go from 87.90 to 87.91 (floor 87.5) and alternatives from 78.59 to 78.61 (floor 78.0). No floor has to be raised either.
- [The next change edits `mkTestApplyEnv` and the apply tests again] → Accepted. Two smaller changes are easier to review.
