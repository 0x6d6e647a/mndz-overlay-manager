# Tasks

## 1. Compile-cache and gate-session cancel fix (D10)

- [x] 1.1 In `src/Smoke/CompileCache.hs`, make `locked` and `helper` catch only synchronous exceptions and rethrow `SomeAsyncException`, following `src/Update/Materialize/Ensure.hs:323`. Verify with a `test/Test/SmokeCompileCache.hs` test: a cancelled `prepareCompileCache` whose helper blocks rethrows `AsyncCancelled` and returns no `running without the compile cache` warning, while a helper that fails non-zero still yields the warning and `CacheOff`.
- [x] 1.2 In `src/Update/Gate/Session.hs`, fill `done` in a `finally` around `k gate stop`. Verify with a regression test in `test/Test/Gate.hs`, adapted from the Q7 spike:
  - it runs the real `withGateSession` and `prepareCompileCache` with a helper runner that blocks;
  - it throws `UserInterrupt` from the body once the helper has started;
  - it keeps the main thread reachable through a live thread holding its `ThreadId`;
  - it asserts the call returns `UserInterrupt` within 2 s.

  Also confirm the test fails, by timing out, when 1.1 and 1.2 are reverted locally.
- [x] 1.3 Confirm `smoke` stops on Ctrl-C during compile-cache preparation (the `smoke-compile-cache` scenario). Verify with a `test/Test/SmokeCompileCache.hs` or smoke-run test showing no run starts and the interrupt propagates as exit 130 through `classifyRunEnd`.

## 2. Shutdown state and press counting (D1, D2, D8)

- [x] 2.1 Add `src/Update/Shutdown.hs`, listed under `exposed-modules` in the `.cabal` file (`app/Main.hs` passes `guardTeardown` and `test/Test/Shutdown.hs` imports it), holding:
  - the press count and first press time;
  - the `hurry` `TVar`;
  - the step registry: register and finish a named step, and read the oldest running step with its age;
  - the outcome (`complete`, `skipped-cleanup`, `abandoned`).

  Verify with unit tests in a new `test/Test/Shutdown.hs` covering:
  - counting;
  - one count per hangup;
  - the oldest-step query;
  - the outcome after a hurry or an abandon.
- [x] 2.2 Extend `termAsInterrupt` (`src/Update/Spine.hs`) to install a SIGINT handler during mutate and restore the previous one afterwards. Route SIGINT, SIGTERM and SIGHUP through one `press` function:
  - press 1 keeps today's `throwTo`, with the hangup redirect first;
  - press 2 sets `hurry` and does not throw;
  - press 3 abandons through an injectable exit action that defaults to `exitImmediately (ExitFailure 130)`.

  Pass the shutdown state to the mutate body, and to `Main` through `UpdateSpineDeps`. Verify with `test/Test/Hangup.hs` probe tests:
  - two SIGINTs leave a cleanup that runs after the first one uninterrupted;
  - SIGHUP then SIGTERM counts 1 then 2;
  - a third signal exits 130 within 1 s while the main thread is blocked in an uninterruptible wait (`uninterruptibleMask_` over an empty `MVar` read);
  - SIGINT's previous disposition is restored after the mutate body.
- [x] 2.3 Print the D6 stop notice for each press: straight to stderr through `hPutLineQuiet` when no panel controller is active, with wording per signal. Verify with probe tests asserting each press's line on stderr, and with the hangup probe asserting the notices land in `hangup.log`.
- [x] 2.4 Document the press meanings in `README.md`:
  - a new "Stopping `update`" passage covering the shared count, what each press does, the notices, and that only the third press can leave overlay changes for the dirty preflight;
  - the Held units paragraph and the session-agent "Closing the terminal" paragraph link to it instead of repeating it.

  Verify against the `project-docs` scenario "Operator wonders whether to press Ctrl-C again".

## 3. Run metrics: interrupt events and shutdown depth (D8, D9)

- [x] 3.1 Record an `interrupt` event (`signal`, `count`) through `mEvent` from the press function, before acting on the press. Verify with a recorder test in `test/Test/Metrics.hs` and a probe test reading `run.jsonl`: two SIGINTs give counts 1 and 2 in order, and HUP then TERM give `HUP`/1 and `TERM`/2.
- [x] 3.2 Add `shutdown` to `run_end` for outcome `interrupted`, taken from the shutdown state (`complete`, `skipped-cleanup`, `abandoned`), with `schema` unchanged at 2. Verify with `test/Test/Metrics.hs` tests for each value, and a check that non-interrupted runs have no `shutdown`.
- [x] 3.3 Add a quick `run_end` path for press 3: bounded at 500 ms, with counters, and rusage or GHC totals left out when they aren't ready. Call it from the abandon action before exiting. Verify with a probe test: after three signals, the last line of `run.jsonl` is `run_end` with `exit_status` 130, outcome `interrupted` and `shutdown` `abandoned`.
- [x] 3.4 Document the `interrupt` event and the `shutdown` values in the README run-metrics paragraph. Verify against the `project-docs` scenario "Operator reads an abandoned run's metrics".

## 4. Skippable teardown and detached holds (D3, D4)

- [x] 4.1 Add `guardTeardown` to `Update.Shutdown`:
  - it skips the step when `hurry` is already set;
  - otherwise it registers the step, runs it in an `async`, and waits on the step or on `hurry` being set, whichever comes first;
  - when `hurry` wins, it cancels the step.

  Verify with `test/Test/Shutdown.hs` tests:
  - a step is skipped when `hurry` is already set;
  - a running step whose fake subprocess blocks is cancelled within 200 ms of `hurry`, even when the guard runs inside `mask_`;
  - a step that completes normally is registered, then finished.
- [x] 4.2 Add a `Teardown` field (a newtype over `Text -> IO () -> IO ()`, so the records keep `Eq` and `Show`), which defaults to running the action (`plainTeardown`), to the config records behind:
  - smoke container removal (`src/Smoke/Container.hs`);
  - materialize session container removal (`src/Update/Process/Docker.hs`);
  - snapshot tar container removal and `rmi` (`src/Smoke/Tree.hs`).

  Wrap those removals in the field. Pass `guardTeardown` from `update` in `app/Main.hs`, and leave the default in place for `smoke`. Verify with existing container and tree tests still passing, plus a test per site showing that a set `hurry` skips the `docker rm` or `rmi` call in the scripted runner.
- [x] 4.3 Run the `git` commands holds run (`src/Update/Held.hs`) in their own process group. Holds already get a dedicated runner, `usdGitRunner`, which `mkHold` uses for every hold command and nothing else uses; in production, build it from `groupedCommandRunner` (the production runner with `create_group = True`) instead of adding a second `aeHoldRun` field. Verify with a test that runs `sh -c 'ps -o pgid= -p $$'` through the grouped runner and asserts the pgid differs from the test process's own. Also confirm the existing held-unit tests still pass with the fake runner.
- [x] 4.4 Verify the `signal-handling` scenario "Second Ctrl-C during container cleanup" in `test/Test/Waves.hs`:
  - a fake smoke container removal that blocks;
  - press 1, then press 2;
  - the unit is held with reason `interrupted`;
  - the removal is abandoned;
  - the shutdown outcome is `skipped-cleanup`.

## 5. Panel stopping state, notices and the waiting-on report (D5, D6, D7)

- [x] 5.1 Add stop operations to `MultiHandle` in `src/CLI/Progress.hs`:
  - mark running rows `stopping`;
  - mark one row `holding`, then a retained `held` row with reason `interrupted`;
  - mark waiting rows `not started`;
  - set the stopping header and its second-press variant.

  Stopped rows show no spinner. Verify with `test/Test/Progress.hs` frame tests for the `cli-activity` scenarios "Header after Ctrl-C" and "Rows change after Ctrl-C".
- [x] 5.2 Have `holdInterrupted` (`src/Update/Apply.hs`) drive the row states. Set rows to `stopping` before the pool cancel, and register the `stopping package work` and `holding <package>` steps. Send its per-unit message through the logger instead of `hPutLineQuiet`, so it is deferred until the panel clears. Verify with `test/Test/Waves.hs` assertions on the recorded row transitions, and that the held-entry lines come after the panel clears.
- [x] 5.3 Write stop notices through the active panel controller under the draw lock. Wait at most 200 ms, then fall back to a direct write. Verify with `test/Test/Progress.hs`:
  - with a live panel, the notice appears before the clear and the frame is intact;
  - with the draw lock held by a stalled thread, the notice still appears within 300 ms.
- [x] 5.4 Add the watchdog: from press 1 it checks the step registry every second, and after 10 s it publishes the oldest step and its age. The panel header shows it. Without a panel, it prints a line on each change of step and at least every 10 s. Register `closing the gate session` and `stopping session agents` as steps. Verify with tests driven by an injectable clock in `test/Test/Shutdown.hs` and `test/Test/Progress.hs`, covering the "Container removal is slow" and "Shutdown without a panel" scenarios.
- [x] 5.5 Extend the README "Stopping `update`" passage with the panel's stopping state and the waiting-on report. Verify against the `project-docs` requirement "README documents stopping update".

## 6. Integration and gates

- [x] 6.1 Run `openspec validate interrupt-shutdown-feedback --strict`, and `grep` the delta specs for "in this change", "as today" and "at the time of this change". Verify the change is valid and the grep is empty.
- [x] 6.2 Run `just check`. Verify it is green: build, ormolu, coverage tests, hlint, stan and weeder, with no new weeder roots or stan excludes.
- [x] 6.3 Manual check in a throwaway terminal with the release binary, on an `update` with at least two packages needing work:
  - one Ctrl-C during gating: notice, stopping panel, held rows, exit 130, `shutdown` `complete`;
  - two quick Ctrl-Cs: units held, overlay matches `HEAD`, `shutdown` `skipped-cleanup`;
  - three Ctrl-Cs: exit within 1 s, `run_end` `abandoned`, and the next run's preflight names any dirty package;
  - a single `kill -TERM` from another terminal: same result as one Ctrl-C.

  Record the outcomes in the change's notes before marking this task.

## Workflow follow-up

- After review, finish the change with `/mndz-openspec-finish`, which syncs the delta specs into `openspec/specs/` and archives the change.
- The wiki handoff `signal-interrupt-other-commands-handoff` stays open; this change covers only `update`'s package work and the shared compile-cache fix.
