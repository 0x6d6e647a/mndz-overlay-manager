# Tasks

## 1. Schedule shared setup during update

- [x] 1.1 Extend CLI.Jobs shared work with smoke operations and slot-free lock waits. Test fresh grants, UnlocksWork ordering, oldest eligible provider first and cancellation without a stale registration.
- [x] 1.2 Replace the image-only wrapper in Update.Spine, app/Main.hs and Test.Waves with the stage runner. Verify both sweeps, each image and each probe acquire exactly one job independently in gate tests.
- [x] 1.3 Scope snapshot scheduling to creation in Smoke.Tree. Use bounded Test.Gate and Test.SmokeRun cases to verify a one-job gate can run before snapshot removal, cleanup survives failure and standalone smoke keeps its setup order.
- [x] 1.4 Schedule protected cache work in Smoke.CompileCache. Test lock contention with all jobs available to other work, admission after locking, disabled cache bypass, cancellation releasing the lock and existing fallback behavior.
- [x] 1.5 Document shared setup under README's update jobs guidance. Verify the described limit against a two-job test where a bootstrap build and snapshot exclude a third step with metrics and progress disabled.

## 2. Display scheduler state

- [x] 2.1 Render one smoke prerequisites row in CLI.Progress. Test every operation label, lock-to-capacity wait transition, running state, stop precedence and row removal after setup in Test.Progress.
- [x] 2.2 Add the bootstrap and snapshot example to README progress guidance. Verify rendering tests show 2/2 jobs and 0/1 pack at sufficient width, preserve accounting under folding and leave package outcomes unchanged.

## 3. Integration and specification checks

- [x] 3.1 Review both deltas against the implemented scenarios and run `openspec validate account-smoke-prerequisites-in-job-slots --strict` with no errors.
- [x] 3.2 Run `just check` and confirm the full hk pipeline passes, including coverage and static analysis.

## Workflow follow-up

- Merge the cli-concurrency and cli-activity deltas into the living specs during sync or archive, scrub stale image-only wording and validate the merged capabilities.
