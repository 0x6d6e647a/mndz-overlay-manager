# Tasks

Line numbers in the handoff and in `design.md` are as of `8469408` (plus handoff A, `cc96b64`, which changed only tests); check them before editing. Test-first: each new test is run on the unfixed tree and must fail before its fix is written. Soaks use the harness described in the archived `stabilize-flaky-tests` notes (`openspec/changes/archive/2026-11-22-stabilize-flaky-tests/notes.md`): the `coverage-dev` binary, a scratch `TMPDIR` outside the repository, one `HPCTIXFILE` per process, `nice -n 19`, one soak at a time, processes stopped by recorded pid and never `pkill -f`.

## 1. Convert an ensure exception into a failed ensure

- [x] 1.1 Add unit tests in `test/Test/Ensure.hs`: with `ecRun` throwing `userError`, both `ensureMaterializeImage` and `ensureNodeGypBootstrap` (default tag) and `ensureMaterializeImage` with an override tag return `Left` whose text starts with `failed to ensure materialize image:` and contains the error text; verify each fails on the unfixed tree by letting the exception escape (`just coverage <pattern>`).
- [x] 1.2 Add a unit test in `test/Test/Ensure.hs` where `ecRun` blocks and the action is cut short with `System.Timeout.timeout`; verify the result is `Nothing` (the asynchronous exception was not converted to a `Left`) and that it passes on the unfixed tree as a guard.
- [x] 1.3 In `src/Update/Materialize/Ensure.hs`, add one unexported helper that runs an `IO (Either Text a)` action, returns `Left (ensureFailedMessage (displayException e))` for a synchronous exception, and rethrows any `SomeAsyncException`; run the bodies of `ensureMaterializeImage` and `ensureNodeGypBootstrap` through it; verify 1.1 and 1.2 pass, the existing `Test/Ensure.hs` tests are unchanged and green, and `just check` has no new stan or weeder finding.
- [x] 1.4 Verify the downstream rule still holds for a failed ensure: `testBunGatePassEnsureFails` and the other `failingEnsure` tests in `test/Test/Waves.hs` pass; verify a withheld consumer is not re-ensured by reading `Spine.hs:565` and confirming `prepare` sees `Just (Left _)` after a failed `runEnsure`.

## 2. Fail-fast pool

- [x] 2.1 Add two tests to `test/Test/Waves.hs`, built on the `testBunGatePassEnsureFails` shape (bun-bin and ralph-tui, 2 jobs) with fresh run ids from `baseSpine`: one where `goAddAndCommit` throws `userError` for paths containing `bun-bin` (the delayed commit), one where the fake `usdEnsureImage` throws `userError`; each bounds the run with `race` against a delay, fails with a clear "update hung" message on timeout, and otherwise asserts the injected `userError` reached the caller with `try @IOException` (never `SomeException`); verify both fail by timing out on the unfixed tree. If the two-package shape does not hang there, rebuild both on the `testOverlapCommitSkipsPrompt` shape (three packages, `gateGrok`, 2 jobs) and verify they then hang.
- [x] 2.2 In `src/Update/Apply.hs`, replace `withAsync (inherit runEnsure)` plus `wait ea` in `runAdmitPool` with `concurrently_ (inherit runEnsure) (mapConcurrently_ (const (inherit worker)) [1 .. panelCount])` inside `withPackPool`, and drop the now-unused `wait` and `withAsync` imports; verify the two tests from 2.1 pass in about 10 ms each, and a worker exception still propagates as before.
- [x] 2.3 Check the cancelled-worker state: read what `aeInFlight` holds when `concurrently_` cancels a worker mid-gate and what `holdInterrupted` does with a non-async exception (`Apply.hs:310`); verify the result matches the design's claim that this is the same as a worker exception today, and record anything different in `design.md` before continuing.

## 3. Documentation and spec

- [x] 3.1 Add one operator-facing line to `CHANGELOG.md` (first-version list): an image ensure that raises is reported as a failed ensure, and an unexpected failure in the apply phase ends `update` instead of leaving it waiting; verify the line states the observable change and uses the same words as the spec delta.
- [x] 3.2 Grep `README.md` and `CONTRIBUTING.md` for `failed to ensure materialize image` and for text describing an update that waits or hangs; verify either no match needs changing, or update the matching file in this change as `project-docs` requires.
- [x] 3.3 Run `openspec validate fail-fast-ensure-thread --strict`; verify it exits 0, and that neither delta contains change-delta residue (“in this change”, “as today”).

## 4. Integration checks

- [x] 4.1 Run the Waves and Ensure groups under load (600 runs of the Waves group via the soak harness); verify 0 failures and an empty scratch `TMPDIR` afterwards.
- [x] 4.2 Confirm the signing agents end with a crashed run: start a fixture run whose delayed commit raises, let it end on the uncaught exception, and verify no gpg-agent or ssh-agent process started by that run remains; if any remains, record it in `design.md` and stop for a decision before claiming nothing is left behind.
- [x] 4.3 Run `just check` a few times; verify it is green each time, including ormolu, hlint, stan, and weeder.
- [x] 4.4 Verify with `git diff --stat` that only `src/Update/Apply.hs`, `src/Update/Materialize/Ensure.hs`, `test/Test/Ensure.hs`, `test/Test/Waves.hs`, `CHANGELOG.md`, and `openspec/` changed.

## Workflow follow-up

- Archive the change after review with `openspec archive fail-fast-ensure-thread -y`, without `--no-validate`; the deltas merge into `ensure-materialize-image` and `update-apply`.
- Trace how a `Left` from the ensure-only path at `Apply.hs:297` reaches the operator, as a separate follow-up.
