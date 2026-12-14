# Proposal

## Why

When the operator presses Ctrl-C while `update` applies packages, nothing on screen changes. The activity panel keeps animating the same rows while the run stops its workers, removes their containers and holds the units in flight, which took 2 to 6 seconds in recent runs. An operator who presses again because the first press seemed ignored abandons that shutdown halfway: no unit is held, no `run_end` is written, and the overlay keeps the half-applied changes, so every later run stops at the dirty preflight until the operator restores the tree by hand. That happened on 2026-12-13.

The same day a `nohup` run that was sent SIGTERM never finished stopping. If the interrupt arrives while the gate session prepares the compile cache, the cache step catches the cancel as an ordinary failure, logs `running without the compile cache: AsyncCancelled`, and the session then waits forever for a gate body that has already thrown. A throwaway spike against the real library code reproduced this every time under the program's own signal handlers. A second SIGTERM did not get through, because the main thread waits on the session without accepting interrupts. Nothing on screen distinguishes this hang from a slow shutdown.

## What Changes

- While `update` applies packages, Ctrl-C, SIGTERM and a terminal hangup share one press count with fixed meanings:
  - 1st: stop as today and hold the units in flight.
  - 2nd: skip the remaining cleanup but still hold. Cleanup means container and image removal, and waiting for those removals.
  - 3rd: quit at once with status 130. Overlay changes may be left in place.
- **BREAKING (operator behavior):** today a second Ctrl-C or SIGTERM abandons the shutdown. It now still holds the units in flight.
- Each press prints one line at once, which stays in the scrollback, saying what the run is doing and what another press will do. When the activity panel is drawing, it also switches to a stopping state: its header says the run is stopping, and each row in flight shows `stopping`, then `holding`, then `held`. Without a panel, the same information appears as plain lines. After a hangup, it goes to `hangup.log`.
- If stopping takes longer than 10 seconds, the run shows which shutdown step it is waiting on and for how long, and keeps that current.
- The third press exits from the signal handler itself, so it works even while the program waits on cleanup that cannot be interrupted.
- `run.jsonl` gains an `interrupt` event for each signal received during package work, with the signal name and the press count. `run_end` gains a `shutdown` field: `complete`, `skipped-cleanup` or `abandoned`. `outcome` stays `interrupted`, and an abandoned run now writes its `run_end` before exiting.
- An interrupt or cancellation during compile-cache preparation is no longer treated as a cache failure. The command stops, both in `update`'s gate session and in standalone `smoke`, and the gate session always closes once the work that uses it has ended, however it ended.
- The README's held-units and session-agent text describes the press meanings.

## Non-goals

- Interrupt handling outside `update`'s package work. The plan phase and the `smoke`, `gencache` and `outdated` commands keep today's single-press behavior, except for the compile-cache fix, which affects `smoke` too. The wider question stays with the wiki handoff `handoffs/signal-interrupt-other-commands-handoff.typ`.
- Making individual cleanup steps faster, or changing how the next run's sweep removes leftover containers and images.
- A configurable shutdown timeout, or a different number of presses.
- Changing how a held unit is captured or rolled back.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `signal-handling`:
  - the shared press count and what each press does;
  - the third press exits even when cleanup cannot be interrupted;
  - the stop notice and the report of what the run is waiting on.
- `held-units`: a second interrupt still holds the units in flight; only the abandon press leaves overlay changes in place.
- `cli-activity`: the panel shows a stopping state, with per-row stopping, holding and held states, and the stop notice is printed right away instead of being deferred like other logs.
- `run-metrics`: the `interrupt` event; the `shutdown` field on `run_end`; an abandoned run still writes `run_end`.
- `smoke-compile-cache`: an interrupt during compile-cache preparation stops the command instead of disabling the cache.
- `update-smoke-gate`: the gate session closes when the gated work ends, including when that work is interrupted.
- `project-docs`: the README describes the press meanings.

## Impact

- `src/Update/Spine.hs`: `termAsInterrupt` also takes SIGINT during package work and counts presses across SIGINT, SIGTERM and SIGHUP, and the third press exits from the handler.
- A new shutdown-state module, owned by the update spine and read by the apply path, the panel and run metrics. It holds the press count, a hurry flag, and a registry of shutdown steps for the waiting-on report.
- `src/Update/Apply.hs` (`holdInterrupted`): row states during holds, and the held messages are routed through the panel.
- `src/CLI/Progress.hs`: the stopping header, the per-row stop states, an immediate notice that bypasses the log hold, and the live waiting-on line.
- Container teardown that is skipped once the hurry flag is set:
  - `src/Smoke/Container.hs` (`rm -f` of smoke containers);
  - `src/Update/Process/Docker.hs` (materialize session containers);
  - `src/Smoke/Tree.hs` (snapshot container and image).
- `src/Update/Held.hs` and `src/Update/Apply.hs`: hold `git` commands run in their own process group, so a second Ctrl-C at the terminal cannot interrupt a hold.
- `src/Smoke/CompileCache.hs` (`locked`) and `src/Update/Gate/Session.hs` (`withGateSession`): the cancel fix.
- `src/Metrics/Recorder.hs`: the `interrupt` event, the `shutdown` field, and a quick `run_end` path for the abandon press.
- `app/Main.hs`: wiring.
- Tests:
  - press-count and handler tests in `test/Test/Hangup.hs`;
  - panel stopping-state tests in `test/Test/Progress.hs`;
  - apply-path hold tests in `test/Test/Waves.hs`;
  - a regression test for the compile-cache cancel hang, adapted from the spike.
- `README.md`: the Held units paragraph and the session-agent "Closing the terminal" paragraph.
- No new host tools or config keys. The `run.jsonl` additions are additive, so `schema` stays 2.
