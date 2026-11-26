# Tasks

## 1. Option, validation, resolution and operator docs

- [x] 1.1 Add `optNetJobs :: Maybe Int` to `Options` and parse `--net-jobs` with `countParser` in `optionsParser` (`src/CLI/Parser.hs`); verify `--net-jobs 0` and `--net-jobs x` report "--net-jobs requires a positive integer" in a parser test.
- [x] 1.2 Update `validateCounts`: `--jobs` applies to update, smoke and gencache only; `--net-jobs` applies to outdated and update only; verify with parser tests that `--jobs 2 outdated`, `--net-jobs 4 smoke`, `--net-jobs 4 gencache` and `--net-jobs 4 list` each fail with "does not apply to this command".
- [x] 1.3 Replace the `resolveJobs` triple with an exported `Counts` record (`cJobs`, `cMakeJobs`, `cXzThreads`, `cNetJobs`) and rename the function `resolveCounts`; net jobs default to the processor count for outdated and update and are independent of jobs; update `testResolveJobs` in `test/Test/CLI.hs` to cover 8 CPUs plain `update` (2/4/4, net 8), `--jobs 1 update` (net 8, tools 8/8), `--net-jobs 3 outdated` (net 3), plain `outdated` (net 8), and one CPU (all 1).
- [x] 1.4 Fix existing parser tests that pass `--jobs` to `outdated` (the global-options parse test using `--jobs 8 ... outdated` in `test/Test/CLI.hs`) to use `--net-jobs`, and assert `optNetJobs`; verify `just coverage CLI` passes.
- [x] 1.5 Update the `outdated` and `update` help footers in `CLI.Parser` (outdated: `--net-jobs` limits concurrent checks, default host CPUs; update: `--net-jobs` limits concurrent planning, default host CPUs, separate from `--jobs`) and add help tests for the `cli-help` scenarios (outdated help describes `--net-jobs` and not `--jobs`; update help separates the two; top-level help lists `--net-jobs`).
- [x] 1.6 Update `README.md`: add the `--net-jobs N` row to the global options table, drop outdated from the `--jobs` row, and change the three examples that pass `--jobs` to `outdated` (build/run note, global-options intro, verbose example) to `--net-jobs`; verify with `grep -n -- "--jobs" README.md` that no remaining example pairs `--jobs` with `outdated`.

## 2. Network fan-out and work budget on net jobs

- [x] 2.1 Add `mapConcurrentlyKind :: Text -> Metrics -> Int -> ...` to `src/CLI/Jobs.hs` and define `mapConcurrentlyN` as its `"jobs"` instance; export it; verify existing `mapConcurrentlyN` tests in `test/Test/CLI.hs` still pass unchanged.
- [x] 2.2 Add `rtNetJobs` to `Runtime` in `app/Main.hs`, filled from `cNetJobs`; switch `runOutdated` (work budget input and `checkOverlayWithDepsPlan`) to `rtNetJobs`; use `mapConcurrentlyKind "net"` in `Update.Check.checkOverlayWithDepsPlan`; verify with a test that checks under `--net-jobs 1` never run two package checks at once (peak concurrency 1) and that waiting checks record `slot.wait` kind `net`.
- [x] 2.3 Add `usdNetJobs` to `UpdateSpineDeps` and pass it from `runUpdatePhases` to `planPackages`; use `mapConcurrentlyKind "net"` in `planPackages`; rename `PlanEnv.peJobs` to `peNetJobs` (or drop it); switch `runUpdate`'s deps plan ops (work budget) to `rtNetJobs`; leave `usdJobs` feeding ReadyPool, disk gate, cargo ops and `aeJobs`; verify with a spine/plan test that `usdJobs = 1, usdNetJobs = 4` plans up to four packages concurrently while apply admits one.
- [x] 2.4 Rename the work-budget parameter in `productionDepsPlanOps`/`productionDepsPlanOpsWithLatch` to net jobs and adjust the `workBudgetCapacity`/`newWorkBudget` doc comments in `src/CLI/Jobs.hs`; verify `test/Test/CLI.hs` capacity assertions (`2*n`, `n=1 -> 2`, `n=0 -> 2`) still pass and the work-budget peak assertion holds.
- [x] 2.5 Update the `--help` and README prose for `update` so the plan/apply split is accurate (planning uses `--net-jobs`, package slots use `--jobs`); verify the `update --help` test from 1.5 and `grep -n "net-jobs" README.md` show consistent wording.

## 3. Run metrics

- [x] 3.1 Change `Invocation` in `src/Metrics/Recorder.hs` so `invJobs :: Maybe (Int, Bool)` and add `invNetJobs :: Maybe (Int, Bool)`, emitted as `jobs`/`jobs_source` and `net_jobs`/`net_jobs_source` through `settingPairs`; keep `schemaVersion` at 1; verify with header tests that an `outdated` header has `net_jobs` and no `jobs`, an `update --jobs 2` header on 8 CPUs has jobs 2 explicit and net jobs 8 default, and smoke and gencache keep `jobs`.
- [x] 3.2 Update `invocationFor` in `src/Metrics/Run.hs` to fill both fields from `Counts` and the explicit-ness of `optJobs` and `optNetJobs`; fix the `Invocation` literals and assertions in `test/Test/Metrics.hs`; verify `just coverage Metrics` passes.
- [x] 3.3 Add a metrics test that a `slot.wait` for check or plan fan-out has kind `net` with the net jobs capacity while apply and gate waits keep kind `jobs`; verify it passes under `just coverage <pattern>`.

## 4. Spec sync and quality gate

- [x] 4.1 Run `openspec validate add-net-jobs-flag --strict` and confirm only the three pre-existing long-requirement warnings remain.
- [x] 4.2 Sync the deltas into `openspec/specs/` and rewrite the `cli-concurrency` Purpose line to name both `--jobs` (package execution slots) and `--net-jobs` (check and plan fan-out); scrub any "in this change" or "as today" phrasing; verify `openspec validate --specs` passes and `grep -rn -- "--jobs" openspec/specs/outdated-command openspec/specs/cli-concurrency` shows no stale `outdated` reference.
- [x] 4.3 Run `just check` and verify it is green; mark tasks complete only after it is.

## Workflow follow-up

- Archive the change with the project's finish workflow after review.
- Confirm a cold-cache `update` records plan-phase `slot.wait` spans with kind `net` and a shorter `phase.plan` than the 54–79s seen at `--jobs 2`.
