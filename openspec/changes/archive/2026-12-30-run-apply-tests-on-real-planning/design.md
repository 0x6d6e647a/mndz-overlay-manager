# Design

## Context

See `proposal.md` for the motivation. This describes the code as of `4784e6d`.

```
update --> planPackages --> planPackage --> applyOverlayFromPlan --> applyNeedsWork --+
                                                                                      +--> applyGitMvWithRemote
tests ---> applyPackagePhase1 --> applyGitMv, applyChannels, applyDepsAndAssets ------+    applyChannelPlan
           applyOverlay ----------^          (plan again, in their own way)                applyDepsAndAssetsFromPlan
```

- Only the planning in front is a copy. Both ways end in the same three functions.
- `planPackage` has tests of its own. What no test covers is the way from its result to the apply step, one ecosystem at a time.
- `applyPackagePhase1` has 72 calls in 66 test functions: 45 calls in `Materialize.hs`, 12 in `GatedPublish.hs`, 10 in `Apply.hs`, 3 in `PythonPackages.hs` and 1 each in `ChannelApply.hs` and `Md5Cache.hs`.
- Weeder counts the tests as users, so it does not report the copy.
- What follows about the tests comes from reading the code. The helper of D1 has not been built yet.

What the copy does differently:

| | Copy | `update` |
|---|---|---|
| Commits, tags and unreadable versions of a cached plan | ignored | used |
| Bun package while `dev-lang/bun-bin` is not selected, but its update would change the plan | planned | refused |
| Step total of a build | planning steps included | without them |
| Package newer than upstream | "local version is ahead of upstream (X > Y)" | "already at latest upstream version" |

## Goals / Non-Goals

**Goals:**

- Apply tests that fail when the plan phase hands over a wrong plan.
- No planning code outside the plan phase.

**Non-Goals:**

- A change to which packages are updated, or to what is requested.
- Tidying the row outcomes that `presentApplyChrome` and `applyNeedsWorkTracked` both work out.

## Decisions

### D1: A test helper that plans and applies one package

It goes into `test/Test/Support.hs`:

```haskell
planAndApplyWith :: Fetcher -> ApplyEnv -> FilePath -> PackageEntry -> IO [ApplyOutcome]
planAndApplyWith fetch env overlayRoot entry = do
  byPkg <- groupByPackage <$> (either (fail . show) pure =<< collectEbuilds overlayRoot)
  planPackage planEnv byPkg entry >>= \case
    PlanNeedsWork _ work -> applyNeedsWork env overlayRoot entry work
    result -> pure (maybeToList (planResultToOutcome result))
```

`planAndApply` is the same with a fetcher that answers `Left "unused"`, as the shared setup does today. It keeps the arguments of `applyPackagePhase1`, so most calls only change their name.

The `PlanEnv` holds:

- **Operations:** `aeDepsPlanOps` with `dpoOverlayRoot` set to the overlay. The shared setup leaves it empty, and channel packages could not read which versions other ebuilds need.
- **Selection:** the package and its overlay ceiling provider. Without `dev-lang/bun-bin` in it, the Bun tests would be refused.
- **Progress, cache:** those of the `ApplyEnv`, so that a recording test sees the planning steps as before.
- **Ebuild reads:** `withNewTreeLock`, as in `update`.

The ebuilds are read from the overlay for each call, because some tests apply twice.

`applyNeedsWork` is exported from `Update.Apply` and `Update.Apply.TestSupport` for this.

Alternative: **run every test through `applyOverlayFromPlan`.** It covers more, but it makes its own progress handle, so tests that record steps would lose them. The two tests of several packages use it (D5).

### D2: What goes and what stays

| File | Goes | Stays |
|---|---|---|
| `src/Update/Apply.hs` | `applyOverlay`, `applyPackagePhase1`, `applyPackagePhase1Tracked` | `applyOverlayFromPlan`, `applyNeedsWork` |
| `src/Update/Apply/GitMv.hs` | `applyGitMv`, `applyChannels`, `packageEbuilds` | `notRenamed`, `nonLiveEbuilds` |
| `src/Update/Apply/Materialize.hs` | `applyDepsAndAssets`, `depsApplyPlanProgress`, `listLocalNonLivePVs`, `contentFixFromAssessment`, `contentFixNeededEnv`, `contentFixNeeded`, `npmPlanDonor`, `materializePlan` | `applyDepsAndAssetsFromPlan`, `listLocalEbuilds` |
| `src/Update/Apply/Env.hs`, `src/Update/Spine.hs` | `aeFetcher` | the rest |
| `src/Update/Apply/TestSupport.hs` | the exports of `applyPackagePhase1`, `contentFixNeeded` and `materializePlan` | the rest |

- **`aeFetcher`** has no reader left. The tests name it on 19 lines and pass their fetcher to `planAndApplyWith` instead. Keeping the field would leave a part of the production record that only tests read.
- **`planDone`**, the number of finished planning steps, is always 0 without the copy. The argument goes from `applyDepsAndAssetsFromPlan`, `materializeDepsPlan` and `materializeStepTotalUpper`. `reviseMaterializeStepTotal` keeps its first argument, which counts finished building steps.
- **`materializePlan`** is an older entry for Go packages with three callers in the tests. They call `applyDepsAndAssetsFromPlan`, as `update` does. It checks the md5-cache first, so the two callers in `test/Test/Apply.hs` have to write matching cache files. The one in `test/Test/GatedPublish.hs` already does.

### D3: Tests first, then the removal

All tests move while the copy still exists. A failure then shows a difference between the two ways, and the old one is still there to compare with. The copy goes only when everything passes.

Two expectations change:

| Test | Change | Wrong today |
|---|---|---|
| `testOpencodeArm64Progress` | `steps:12` becomes `steps:9`, twice. The recorded steps stay at 12: 3 of planning and 9 of building. | the test, and `cli-activity` |
| `testGitMvResidualSoftHardDirty` | none. It expects "ahead of upstream" and passes once `update` says so (D4). | the program |

Any other change of an expectation is a finding. It has to be judged first, not adjusted.

### D4: The "ahead of upstream" message

- `src/Update/Check.hs` gets the text as a function beside `waitingNote`. `notRenamed` uses it too, so that there is one wording.
- `planGitMv` gets a case for `Ahead`. It soft-skips with that text, and it goes through `tell`, which records the waiting note. `reportPlans` logs that note, and the skip is logged with the outcomes.
- When the versions are equal, a waiting note still replaces "already at latest upstream version". That combination would say the same thing twice.

`outdated` keeps its own wording, `dev-lang/bun-bin is ahead of upstream (1.5.0 > 1.4.4)`. It already shows both warnings.

`README.md` gets one sentence in the "Targets" paragraph of `update`, with the example of the spec.

### D5: Tests that check something only the copy was tested for

| Test today | Becomes |
|---|---|
| `testApplyOverlayJobs1SoftHardMix` | the same checks through `planPackages` and `applyOverlayFromPlan`. This includes the error for an overlay that is not a git work tree. `applyOverlayFromPlan` has that check, but no test reaches it. |
| `testApplyOverlayJobsConcurrent` | the same checks through the same two functions. `testOverlayCommitLock` keeps testing the lock alone. |
| `testApplyProgressSoftSkipHandle` | a test of the planning row. It checks all three outcomes: a package without a policy is skipped, a failed fetch fails, and a newer version is a success. |
| the `contentFixNeeded` test | the same three Manifests through `planPackage`: without a Manifest and without the vendor entry the version is planned as a content fix, and with a complete one the package is skipped. |

For the planning row, `planEach` in `src/Update/Apply/Plan.hs` hands its inner part to a new exported function:

```haskell
trackedPlan :: MultiHandle PackageKey -> PackageKey -> IO PackagePlanResult -> IO PackagePlanResult
```

It starts the row, runs the plan and reports the outcome. `planEach` makes its own progress handle, so a test cannot see the rows without this. `update` and `rebuild` both go through it, and no test checks these rows today.

Alternative for the row: **read the drawn panel.** It needs no export, but the test would depend on the layout.

### D6: The spec of the step total

`openspec` keeps every scenario of a modified requirement, and the title of the wrong scenario is the wrong statement itself. So "Step progress of long package work" replaces the requirement, with the other four scenarios unchanged.

## Risks / Trade-offs

- [The helper does not work for some kind of package] → The first use of it runs all 72 calls before anything is removed. If a test needs more than a different fetcher or setup, stop and ask.
- [The helper is another copy that can drift] → It calls the two real functions and decides nothing itself. Only the selection differs from a run of `update`, and D1 says why.
- [A Bun test passes because the provider is always selected] → The refusal has its own tests in `test/Test/CheckPlan.hs`, which call `planPackage` with the Bun package alone.
- [An ebuild that cannot be read stops the whole plan phase] → Not new, and not hidden by this change. No apply test covers it today. It is the next change.
- [Coverage drops] → Not expected. Calculated from the data of the last gate, expressions go from 87.91 to 88.03 (floor 87.5) and alternatives from 78.59 to 78.68 (floor 78.0). Both are less than 1.0 point above their floor, so no floor has to be raised either.
