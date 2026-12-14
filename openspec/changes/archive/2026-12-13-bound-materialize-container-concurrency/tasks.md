# Tasks

## 1. Job retention and FIFO compression

- [x] 1.1 Change CLI.Jobs pack admission to retain the job and claim an idle compressor directly. Replace the Test.CLI expectation that a third job starts while the second waits. Verify single-job continuation ahead of queued work and handoff at full capacity.
- [x] 1.2 Implement FIFO tickets and exception-safe release. Use barrier-driven tests for provider priority, a racing arrival, repeated packs, head cancellation and failed tar. Assert no overlap or leaked grant and retain same-package exclusion.
- [x] 1.3 Verify ordinary waits still yield capacity and Test.Gate still excludes simultaneous pack and gate with one job. Check the non-update semaphore path retains failure recovery.
- [x] 1.4 Document job retention and FIFO in README and check all concurrency descriptions for stale blanket statements about waits.

## 2. Combined package container bound

- [x] 2.1 Check Update.Apply.Materialize, Update.Process.Docker and Smoke.Container lifetimes and keep package sessions within held jobs through teardown. Use a fake Docker runner to assert one session across preparation and pack and a combined peak at most N with mixed work, more than N ready packages and jobs 1 and 2.
- [x] 2.2 Cover partial startup, cancellation, removal failure and stop escalation. Verify no replacement starts above capacity, including with metrics off, and no normal teardown is skipped.
- [x] 2.3 Update README with the combined limit and exclusions. Check the two-job example allows two package containers plus shared tools.

## 3. Operator progress

- [x] 3.1 Update grant snapshots and progress rendering. Test one pack owner and one waiter reporting 2/2 jobs and 1/1 pack with correct crate or compression text, no waiter spinner, correct resume counters and unchanged totals under folding.
- [x] 3.2 Replace obsolete terminal fixtures and README examples. Verify two smoke jobs show an idle packer with ordinary execution waiters, and stop and hold messages still take precedence.

## 4. Run metrics

- [x] 4.1 Track live and peak package counts across both container lifecycles and emit them in update samples. Test short overlaps between samples, tools exclusion, startup failure and return to zero after cleanup.
- [x] 4.2 Extend pack spans with admission reason and wait duration. Test immediate and queued requests, preserved kind and capacity, cancellation and absence of an extra jobs wait.
- [x] 4.3 Read current cgroup memory at both contention boundaries for the correct session. Use fixture roots to verify distinct entry, exit and peak values, unavailable readings, interrupted waits and no sampling with metrics disabled.
- [x] 4.4 Document additive fields and missing-value semantics in README. Compare examples against recorded JSON fixtures and verify older schema 2 events remain readable.

## 5. Integration verification

- [x] 5.1 Review the four deltas against the living specs for merge completeness, including obsolete wait rules and utilization scenarios. Run `openspec validate bound-materialize-container-concurrency --strict`.
- [x] 5.2 Run `just check` (hk check) and resolve failures. Mark tasks complete only after their checks pass.

## Workflow follow-up

- Merge the deltas into the source of truth during sync or archive, scrub superseded scheduling examples and validate the merged specs.
