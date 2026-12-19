# Tasks

## 1. Configuration and budget

- [x] 1.1 Add the automatic or explicit setting to `Config.Types`, reuse byte parsing and thread it through `SmokeEnv` and preparation. Update fixtures and test omission, `"auto"`, zero, existing size formats and invalid values in `Test.Config`.
- [x] 1.2 Calculate both budgets, raw demand, reserve and bound from a single inspection in `Smoke.CompileCache`. Test 50, 66 and 26 GiB automatic examples, a reserve above 24 GiB, explicit limits, zero floors, byte rounding, ties and compiler size limits in `Test.SmokeCompileCache`.
- [x] 1.3 Update the README config row, example and budget explanation. Check the examples against planner tests, including how to retain the 24 GiB size policy and how compression and growth affect apparent sizes.

## 2. Cleanup and eviction history

- [x] 2.1 Extend inspection, planning and helper application for root-owned removal markers. Test old volumes, invalid input, zero logical size, last-use versus eviction time, 14-day demand, reset with and without caching, inventory removal and idle expiry. Assert that stale history is never counted twice.
- [x] 2.2 Protect planned standalone packages and all gate keys during budget eviction. Test both `dolt` caches, held units, single-type cleanup, untouched other volumes, 24-hour protection, 30-day pruning and remaining excess against the cache scenarios.
- [x] 2.3 Separate preparation protection from actual use. Exercise helper scripts with isolated fixtures and scripted runners for both ownership layouts. Verify pending entries survive concurrent cleanup, preparation expires, helper failure disables caching and cancellation stops setup.
- [x] 2.4 Log the removal summary, applicable excess reasons and independent oversized override warning. Assert counts, units, mixed removal reasons, clamped overrides, equality, repetition on consecutive commands and silence on opt-out. Document these messages and marker lifetime in the README.

## 3. Actual starts and advice

- [x] 3.1 Consume eviction history at actual use under the existing package lock in native and prefix setup. Carry the result into command state and the run report. Test held or skipped packages, failed builds, expiry, overlapping commands and two types across eight starts yielding two re-creations.
- [x] 3.2 Implement eligibility and recommendation selection. Test raw demand versus headroom, 1 GiB accumulated within seven days, 14-day re-creation, ordinary turnover, unrounded auto preference, rounded partial increases and insufficient space.
- [x] 3.3 Serialize advice delivery and stamp replacement under the cache lock. With controlled time and concurrent callers, verify the 24-hour boundary, the 25% exception, absent numeric values, stamp errors and cancellation without consuming cooldown.
- [x] 3.4 Wire delivery after the smoke summary and at gate close. Verify ordering with and without progress, ordinary failures, update stop presses, unchanged stdout and no advice on interrupt or disabled caching in smoke and gate tests. Document warning timing and recommendations in the README.

## 4. Run metrics

- [x] 4.1 Extend cleanup recording with both budget calculations, reasons, demand, protected caches and planned re-creations. In `Test.Metrics`, check every field from the metrics delta, retained labels, nulls and schema compatibility.
- [x] 4.2 Add post-run apparent bytes to the existing report only when recording and attach actual re-creation status. Test parsing with Rust sections, unreadable sizes, zero, opt-out and absence of the measurement under `--no-metrics` in report and container tests.
- [x] 4.3 Record the final advice event separately. Verify all outcomes, actual counts, held candidates, interruption and metrics-independent warnings. Update README run metrics and compare the documented fields with recorded fixtures.

## 5. Integration and verification

- [x] 5.1 Exercise standalone and gated flows together with fake runners, verifying one startup pass, no mid-command enforcement, existing lock and job-slot behavior, and no regression in reset, opt-out, interruption or failure handling. Run focused `just coverage` patterns for affected suites.
- [x] 5.2 Run `openspec validate smoke-compile-cache-auto-budget --strict` and `just check` (includes `hk check`). Resolve failures before closing the relevant tasks and verify the diff contains no generated build outputs or weakened analysis settings.

## Workflow follow-up

- At finish, merge both deltas into the living specs, scrub superseded default and warning language, verify retained scenarios and purposes, validate the merged specs and archive through OpenSpec.
- Review the first real command after rollout for its removal line, budget, limiting factor, actual re-creations and advice outcome. While the sharing experiments use the real volumes, obtain operator approval before running `smoke` or `update` against them.
