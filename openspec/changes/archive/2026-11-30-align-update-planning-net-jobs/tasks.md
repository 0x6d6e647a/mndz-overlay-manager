# Tasks

## 1. Focused regression baseline

- [x] 1.1 Run `just coverage 'net jobs bound planning independent of jobs'` and confirm the existing `CheckPlan` case passes before any change.

## 2. Entry-point regression test

- [x] 2.1 Share the peak-concurrency fetcher between `test/Test/CheckPlan.hs` and `test/Test/Waves.hs` (move or export it; no duplicate), and confirm `just coverage 'net jobs bound planning independent of jobs'` still passes.
- [x] 2.2 Add a `Waves` harness variant that sets `usdJobs` and `usdNetJobs` independently, and a test that runs `runUpdatePhases` with `usdJobs = 1`, `usdNetJobs = 2` and asserts a peak of two concurrent plans. Verify with `just coverage` on the new test name.
- [x] 2.3 Extend that test with `usdJobs = 2`, `usdNetJobs = 1` and assert a peak of one concurrent plan. Verify the test passes, and that it fails when `usdNetJobs` is temporarily replaced by `usdJobs` at the `planPackages` call in `src/Update/Spine.hs` (revert that edit afterward).

## 3. Spec reconciliation

- [x] 3.1 Run `openspec validate align-update-planning-net-jobs` and confirm the `update-command` MODIFIED delta is valid. The only expected output is the long-requirement warning, which the existing requirement already triggers; do not split or trim it in this change.
- [x] 3.2 Re-run a search over README, CONTRIBUTING, AGENTS, `src/CLI/Parser.hs` and `openspec/specs/` for text assigning plan concurrency to `--jobs`, and confirm the only remaining hit is the delta being synced. If anything contradicts the net-jobs contract, amend it in this change.

## 4. Closing gate

- [x] 4.1 Run `just check` from the repository root and confirm it is green.

## Workflow follow-up

- Archive the change so the delta syncs into `openspec/specs/update-command/spec.md`, then confirm the plan-phase requirement names `--net-jobs`.
