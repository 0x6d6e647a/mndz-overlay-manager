# Design

## Context

See proposal.md (Why) for the incident. The current state that shapes the approach:

- **Signals during package work.** `termAsInterrupt` (`src/Update/Spine.hs`) wraps `update`'s mutate phase. It installs SIGTERM and SIGHUP handlers that `throwTo` the main thread a `UserInterrupt`. SIGINT is left to GHC's default handler, which does the same on every press. So every press re-throws at the main thread, and whatever cleanup the main thread is in at that moment is cut short.
- **Stopping order today:**
  1. `runAdmitPool` is cancelled. Each worker's finalizers stop its subprocesses and run `docker rm -f` on its containers (`src/Smoke/Container.hs:796`, `src/Update/Process/Docker.hs:529`, `:645`).
  2. `holdInterrupted` (`src/Update/Apply.hs:331`) holds each unit in `aeInFlight`. It writes each result straight to stderr while the panel is still drawing.
  3. The panel closes, then the gate session closes (snapshot `rm`/`rmi`, `src/Smoke/Tree.hs`), the agents stop, and `run_end` is written.
- **Holds spawn `git` children** (`git diff --binary`, `git restore`, `src/Update/Held.hs:300`, `:320`). These run in the terminal's foreground process group, so a second Ctrl-C at the terminal also sends SIGINT to the `git` process in the middle of a hold.
- **The waits cannot be interrupted.** `withAsync` in `async-2.2.6` uses `uninterruptibleCancel`. While the main thread waits there, nothing `throwTo` sends can reach it. The Q7 spike showed this, and showed that `termAsInterrupt`'s installed handlers keep the main thread reachable, so GHC's deadlock detection never rescues a wait that cannot end.
- **The compile-cache hang.**
  - `locked` in `src/Smoke/CompileCache.hs` uses `try @SomeException`, so it also catches `AsyncCancelled`.
  - `withGateSession` (`src/Update/Gate/Session.hs`) fills `done` only after its body returns normally, so a body that throws leaves the session waiting forever.
- **Panel output.** The panel (`src/CLI/Progress.hs`) defers co-log messages until it clears (`pcLogHold`), and redraws on its own loop. Run metrics already have a generic `mEvent`.

## Goals / Non-Goals

**Goals:**
- Only the third press can cut holds short. Neither the program's own reaction to a press nor the signal the terminal sends to child processes can interrupt a hold.
- One shutdown state that the signal handlers, the apply path, the panel, the cleanup sites and run metrics all read, rather than flags threaded separately through each.
- Every stop-path change is testable without a terminal, by driving the shutdown state and the handlers directly.

**Non-Goals:**
- Changing how cleanup is done when it does run: the container names, the sweep, or the order of agent stop relative to the panel.
- Interrupt handling outside the mutate phase, apart from the compile-cache fix, which `smoke` shares.
- A general cancellation framework for every subprocess the program starts.

## Decisions

### D1. One shutdown state per mutate phase

A new module, `Update.Shutdown`, owns:
- the press count (atomic);
- a `hurry` flag in a `TVar`, so waits can block on it;
- the first press time;
- a registry of running shutdown steps, each with a name and start time;
- the outcome (`complete`, `skipped-cleanup` or `abandoned`).

`Main` creates it and passes it to the spine through `UpdateSpineDeps` (`usdShutdown`), beside `usdHangupLog` and `usdOnHangup`, because `Main` also builds the smoke container and snapshot configurations that take its teardown guard. `termAsInterrupt` takes it for the mutate body. Apply, the panel, the cleanup sites and the recorder get read-only views through their existing config records.

*Alternative considered:* a process-global `IORef`. Rejected: it hides a dependency that stan and the tests would then have to work around, and the panel and apply already receive config records.

### D2. Presses are counted in the handler, and only the first one throws

During mutate, `termAsInterrupt` also installs a SIGINT handler and restores the previous one afterwards, as it does for SIGTERM and SIGHUP. Every handler calls one `press signal` function. It:
1. bumps the count; a hangup counts only once, using the existing `fired` guard;
2. records the `interrupt` event;
3. prints the stop notice (D6);
4. acts on the count:
   - **1:** the existing path. After a hangup, redirect output first, then `throwTo` the main thread `UserInterrupt`.
   - **2:** set `hurry`. No `throwTo`, because the main thread is already unwinding, and a second exception is what cuts holds short today.
   - **3:** abandon (D8).

*Alternative considered:* keep using `throwTo` for press 2, and mask the holds uninterruptibly. Rejected: that still cannot skip a `docker rm` the main thread is blocked behind, and masking the holds would make a hung hold impossible to escape except by press 3. Press 3 has to exit from the handler anyway (D8).

### D3. Cleanup that can be skipped goes through a teardown guard

The skippable steps are: container removal for smoke and materialize sessions, the snapshot tar container's `rm`, and the snapshot `rmi`. Each config record that runs one gets a `Teardown` field, a newtype over `Text -> IO () -> IO ()` so the records keep `Eq` and `Show`. The default runs the action unchanged, so `smoke` and the tests keep their behavior. `update` passes `Update.Shutdown.guardTeardown`, which:
- skips the step when `hurry` is already set;
- otherwise registers the step (D7), runs it in an `async`, and waits on whichever finishes first: the step, or `hurry` being set. Both are STM waits, so this works inside the masked finalizers it runs in. When `hurry` wins, the step's async is cancelled, which stops its subprocess as the run-metrics requirement on interrupted subprocesses already guarantees.

The next run's sweep removes anything left behind, because the containers and the snapshot image carry the pid label.

Holds, the agent stop and the `run_end` write never go through the guard.

### D4. Hold subprocesses leave the terminal's process group

The `git` commands a hold runs are started in their own process group. The hold path already has its own `CommandRunner`, `usdGitRunner`, which `mkHold` uses for every command a hold runs and which nothing else uses:
- in production, `Main` builds it from `groupedCommandRunner`, the production runner with `create_group = True`;
- tests pass their usual runner.

`ProcessRequest` is constructed at about 140 call sites, so a per-request flag would ripple through all of them. The dedicated runner keeps the change to the hold path. A second Ctrl-C at the terminal then reaches only the program, whose handler does not throw (D2). A hold therefore always runs to the end unless press 3 exits the process.

*Alternative considered:* run every child in its own process group. Rejected for this change: today the first Ctrl-C reaches every running child directly, which makes stopping faster. Changing that is a separate decision.

### D5. Holds report through the panel

`holdInterrupted` gets the per-row stop states (`stopping`, `holding`, `held`) through new `MultiHandle` operations:
- at press 1, the main thread sets every running row to `stopping` before cancelling the pool;
- each hold sets its row to `holding`, then to a retained `held` row with reason `interrupted`, which uses the existing failure presentation;
- waiting rows become `not started`.

The per-unit message that today goes to stderr through `hPutLineQuiet` goes through the logger instead, so it is deferred until the panel clears. After a hangup, that is `hangup.log`. Without a panel, the logger writes it straight away.

### D6. The stop notice bypasses the log hold, under the draw lock

The handler writes the notice through the active `PanelController`:
1. take the draw lock;
2. clear the panel's band;
3. write the line;
4. let the next frame redraw below it.

The handler waits at most 200 ms for the lock (`tryTakeMVar` in a short loop). If it doesn't get it, it writes the line directly, so a wedged panel cannot block a press, and press 3 in particular. Without a panel, it writes straight to stderr through `hPutLineQuiet`.

Notice texts:
- **press 1:** `Stopping: holding units in progress. Press Ctrl-C again to skip container cleanup, a third time to quit at once.`
- **press 2:** `Skipping cleanup; still holding units. Press Ctrl-C again to quit at once and leave overlay changes in place.`
- **press 3:** `Quitting without finishing holds. Overlay changes may be left in place; the next update's dirty preflight names them.`

For SIGTERM and SIGHUP the wording names the signal instead of Ctrl-C.

### D7. The waiting-on report comes from the shutdown registry

These steps register in the D1 registry:
- guarded teardown (D3);
- `stopping package work`, around the pool cancel in Apply;
- `holding <package>`, per hold;
- `closing the gate session`;
- `stopping session agents`.

From press 1, a watchdog thread checks the registry every second. Once 10 seconds have passed since press 1, it publishes the oldest running step and its age:
- the panel reads that on each frame and shows it in the header;
- without a panel, the watchdog prints a line each time the step changes, and at least every 10 seconds while it stays the same.

*Alternative considered:* the recorder's open spans. Rejected: they don't exist under `--no-metrics`, and they include long-lived spans (`lifecycle`, `smoke.snapshot`) that don't describe a shutdown step.

### D8. Press 3 exits from the handler

The handler:
1. sets the outcome to `abandoned`;
2. prints the press-3 notice (D6);
3. asks the recorder for a quick `run_end` (`outcome` `interrupted`, `exit_status` 130, `shutdown` `abandoned`), bounded at 500 ms, with counters but without rusage or GHC totals if those aren't ready;
4. calls `exitImmediately (ExitFailure 130)`.

Finalizers do not run. What happens to what they would have cleaned up:

| Left behind | What happens to it |
|---|---|
| Agents | Exit on their own, through their supervisors' parent-death signal |
| Containers and snapshot image | Removed by the next run's pid-label sweep |
| Tree file locks | Released when their file descriptors close |
| Temp run root | Stays, as after any failed run (nothing sweeps it) |

*Alternative considered:* `throwTo` with a special exception. Rejected: the spike showed it cannot reach a main thread that waits uninterruptibly.

### D9. `run_end` gets `shutdown` from the shutdown state

`classifyRunEnd` keeps mapping `UserInterrupt` to `130`/`interrupted`. The recorder adds `shutdown` from the shutdown state:
- `skipped-cleanup` when `hurry` was set;
- `abandoned` from D8;
- otherwise `complete`.

`interrupt` events go through the existing `mEvent`, with fields `signal` and `count`. Both are additive, so `schema` stays 2.

### D10. Compile-cache and gate-session cancel fix

- `locked` and `helper` in `src/Smoke/CompileCache.hs` catch only synchronous exceptions, and rethrow `SomeAsyncException`. This follows the pattern `src/Update/Materialize/Ensure.hs:323` already uses.
- `withGateSession` fills `done` in a `finally` around `k`, so the session always closes once the body ends.
- The regression test is adapted from the spike. It runs the real `withGateSession` and `prepareCompileCache` with a blocking helper runner, interrupts the body, and asserts the call returns within 2 s. The test must keep the main thread reachable, for example by holding its `ThreadId` in a live handler or thread. Otherwise GHC's deadlock detection rescues the unfixed code after about 0.3 s, and the test passes without the fix.

## Risks / Trade-offs

- [A hold hangs, for example `git` waiting on a lock] → Press 2 does nothing more. After 10 seconds the watchdog shows `holding <package>` and its age, and press 3 exits. This is the intended escape.
- [The handler prints while another thread holds the draw lock] → Bounded wait, then a direct write (D6). The worst case is one frame drawn over the notice; the line stays in the scrollback.
- [`exitImmediately` skips the temp-run-root cleanup] → Accepted for press 3 only. The root is kept, as after any failed run.
- [Detaching hold subprocesses changes which processes the terminal reaches] → Limited to the `git` commands a hold runs (D4). Those commands are short and are not the work the operator is trying to stop.
- [The teardown guard adds an async per cleanup step] → There are a handful of steps per run, and only during stopping or session close.
- [Behavior change for a second press] → Recorded as **BREAKING** in the proposal, and documented in the README.

## Migration Plan

No data migration is needed:
- `run.jsonl` consumers see two additive fields, so `schema` stays 2;
- leftover containers from abandoned runs are already covered by the sweep.

Rolling back means reverting the change. Runs recorded under it still parse.
