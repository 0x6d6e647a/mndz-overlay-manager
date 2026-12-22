# Tasks

## 1. Failure text and classification (D1, D2, D6, D8)

- [x] 1.1 Add `src/Metrics/Failure.hs` to `exposed-modules` (the executable and tests use it) with `RunFailure` and `cleanRecordedText`, and move `stripAnsi` there from `src/Smoke/Container.hs`. Verify with `test/Test/Metrics.hs` tests: a secret is redacted, including one that crosses the 4,096-character cut and one split by a colour code; colour codes go and line breaks stay; a 5,000-character text ends with a marker saying 904 more characters; a 4,096-character text is unchanged. The existing smoke log-parsing tests still pass.
- [x] 1.2 Extend `RunEnd` with an optional reason and rewrite `classifyRunEnd` to the D2 table. Verify with a table test covering every row, with work started and not started, and update the call in `test/Test/SmokeRun.hs`.
- [x] 1.3 Write `reason` in `run_end` after `outcome`, cleaned with the run's redactor, and make an exception whose text cannot be rendered fall back to a fixed text. Verify with `withRunMetrics` tests: a `RunFailure` gives its text and passes through; an uncaught `IOException` gives `crashed` with no backtrace, and is rethrown; an exception whose `show` throws still rethrows the original; interrupted, abandoned and successful runs have no `reason`.
- [x] 1.4 Clean `reason` attributes on span ends in the recorder. Verify with a recorder test: a `package` span ended with a reason containing a registered secret records `<redacted>`.
- [x] 1.5 Set `schemaVersion` to 3. Verify by updating the two schema assertions in `test/Test/Metrics.hs`.

## 2. Work-started marker (D3)

- [x] 2.1 Add `mWorkStarted` to `Metrics` and `noopMetrics`, back it with `recWorkStarted`, and remove `packageSpanName` and its check. Verify with recorder tests: a `package` span followed by a failure is `early-exit`; the marker followed by a failure is `failed`; the unknown-target test still gives `early-exit`, status 1 and phase `select`.
- [x] 2.2 Call it from `applyOverlayFromPlan`, `runSmoke`, `cleanManagerDistfilesKeeping`, `runGencache` and `runOutdated` at the D3 points. Verify in the existing suites with a recording or counting `Metrics`: `runSmoke` marks work only after its session opened, and not when the image fails; `eclean` does not mark on either refusal and does before a removal. Check the `gencache` and `outdated` calls in `app/Main.hs` by reading, since no test runs the executable.

## 3. Exits carry their reason (D1, D4)

- [x] 3.1 Add the pure outcome functions beside `foldExitHardFail` in `src/Update/Apply.hs`: the failure reason and the applied, skipped and failed counts. Verify with unit tests: one and several packages, two versions of one package named once, a run-level failure alone and mixed with packages, no failures, and a run-level failure not counted as a package.
- [x] 3.2 Keep failed item names in `SmokeSummary` and add the pure smoke reason. Verify by updating the summary assertions in `test/Test/SmokeRun.hs`, plus a test naming one failed run with its type.
- [x] 3.3 In `app/Main.hs`, make `dieError` throw `RunFailure`, convert the exits at `:381`, `:385`, `:725` and `:942`, use the new counts, and catch `RunFailure` in `runProgram` to exit 1. Verify that `grep -n 'exitWith' app/Main.hs` shows only the catch and the metrics startup failure. Then run the built binary with an unknown target against a throwaway overlay and config, with `XDG_STATE_HOME` in the scratchpad, both recorded and with `--no-metrics`: each exits 1 with the same stderr text as before.
- [x] 3.4 Add the incident test in `test/Test/Waves.hs`: run the spine under `withRunMetrics` with `usdOverlaySync` returning `SyncAhead`, and throw `RunFailure` on its `Left`. Verify that `run_end` has outcome `early-exit`, status 1, last phase `mutate` and a `reason` naming the branch, upstream and commits, and that no ebuild changed. Add the same check for a failed signing unlock, and a run with a failing package that gives `failed`.

## 4. Log events (D5)

- [x] 4.1 Add the recording log action to `Metrics.Failure`. Verify with recorder tests: errors and warnings are written with `level` and a cleaned `message`; info and debug are not; a failing recorder does not reach the caller.
- [x] 4.2 Add `pcHeldLogger` to `ProgressConfig`, use it at both `flushLogHold` calls, and compose the hook into the loggers in `runProgram`. Verify with a test that opens a panel, logs a warning while it is held and closes it: the message is shown once and there is one `log` event, timed before the panel closed. A second test with verbosity `error` still records a warning.

## 5. Span fixes (D7)

- [x] 5.1 Open a `package` span for a package that fails or is skipped before it starts. Verify with `instrumentMultiHandle` tests: an unstarted failure and an unstarted skip each give one span with the reason; a started package still gives one span; a second failure after the end adds none.
- [x] 5.2 End `smoke.run` spans from the run's result through the pure mapping in `src/Smoke/Container.hs`. Verify with a test of the mapping for a pass and a failure, and that `gate.run` spans are unchanged in the gate tests.

## 6. README

- [x] 6.1 Update README "Run metrics": the outcome values, `reason`, the `log` event, redaction and the 4,096-character limit, `schema` 3 and what `completed` meant before, and the existing mentions of schema 2. Verify against both `project-docs` scenarios, and that `grep -n 'schema' README.md` shows no stale statement.

## 7. Integration

- [x] 7.1 Run `openspec validate record-run-failure-reason --strict` and `just check`. Both pass, with no change to the stan or weeder configuration.
- [x] 7.2 Record a real failing run with the built binary, using the throwaway overlay and state directory from 3.3, and read its `run.jsonl`: `schema` is 3, one `log` event has the error, and `run_end` has `early-exit` with the same text as `reason`. Do not use the real overlay.

## Workflow follow-up

- Archive the change, which merges the `run-metrics` and `project-docs` deltas into `openspec/specs/`.
