# Design

## Context

See `proposal.md` for the problem. The code facts that shape the approach, all checked on `8469408` (handoff A, `cc96b64`, changed only tests):

- `runAdmitPool` (`src/Update/Apply.hs`, around line 699) runs `withAsync (inherit runEnsure)` beside `mapConcurrently_ worker`, then `wait ea`. A worker exception propagates at once and cancels the ensure thread. The reverse does not happen: an exception in the ensure thread sits in the `Async` until every worker returns, and the workers never return.
- The ensure thread calls `meImageEnsure`, which production wires to `Spine.runEnsure` (`t0Ensure`). That closure computes floors, calls `usdEnsureImage`, and stores the result with `recordEnsure` into `t0EnsureOutcome`. It then runs `finishDelayedCommit` before `failEnsureWork`, which is what makes a failed ensure keep bun-bin's commit.
- `prepare` (run on a worker for each withheld consumer) reads `t0EnsureOutcome`. When it is `Nothing` it runs `runEnsure` again. A raise inside `runEnsure` therefore leaves the outcome unrecorded and gets retried on a worker.
- Production wires exactly two ensure entry points, both `TreeLock -> EnsureConfig -> NeededFloors -> IO (Either Text _)`, only in `app/Main.hs`: `ensureMaterializeImage` and `ensureNodeGypBootstrap`. `Ensure.hs` has no exception handler. It already maps `IOException` from overlay reads through `withOverlayTreeChecked`, but not from `ecRun` (a bare `readCreateProcessWithExitCode`) or the sidecar read.
- `holdInterrupted` is wired only to `SomeAsyncException` (`Apply.hs:310`). A synchronous exception from the pool leaves renamed ebuilds uncommitted and holds nothing. The dirty-path preflight catches that on the next run. This is already true for worker exceptions.
- The GPG and SSH agent sessions each have a parent-death supervisor, so a process that ends on an uncaught exception does not leak agents. Read from the code comments, not run.

## Goals / Non-Goals

**Goals:**

- No exception on either side of the pool can leave `update` waiting.
- An exception raised by an image ensure becomes the same failed ensure as any other, so the existing consequences hold (full-path units hard-fail, independent packages continue, bun-bin's delayed commit still lands, withheld consumers fail without a second attempt).
- Interrupts and cancellation keep their current path.

**Non-Goals:**

- Anything listed under Non-goals in `proposal.md`.
- Changing how a worker exception is reported or held.
- A new top-level exception handler in `app/` or `Spine.hs`.
- `ensureToolsImage` (the Portage tools image), which `app/Main.hs` runs through `withToolsSession` and which is not wired into the apply pool's ensure thread.

## Decisions

### 1. Fail-fast pool: `concurrently_` replaces `withAsync` + `wait`

`runAdmitPool` runs `concurrently_ (inherit runEnsure) (mapConcurrently_ (const (inherit worker)) [1 .. panelCount])`. When either side throws, `concurrently_` cancels the other and rethrows the original exception, so the caller sees the real error in about 10 ms. `wait` and `withAsync` leave the import list. This is the backstop: it guarantees no hang whatever else is raised, including exceptions this change does not convert.

Alternatives: an explicit `race` against a watchdog (adds a clock, and a stall is a different problem); wrapping only `runEnsure` in a handler that kills the workers (re-implements `concurrently_` and still has to deliver the exception).

### 2. Conversion lives in `Ensure.hs`, at both entry points

One internal helper turns a synchronous exception from an `IO (Either Text a)` action into `Left (ensureFailedMessage (displayException e))`. It rethrows any `SomeAsyncException` unchanged. Both `ensureMaterializeImage` and `ensureNodeGypBootstrap` run their body through it. The helper is not exported.

Why here: it makes the entry points total, so every call site is fixed with two edits: the ensure thread, `prepare` on a worker, the pre-apply main-thread call at `Spine.hs:764`, and the node-gyp bootstrap on a worker. The `Left` goes through `recordEnsure`, so `prepare` finds `Just (Left …)` and fails the consumer without a second attempt. It follows the existing convention of converting at the source (`withOverlayTreeChecked`, `tryEbuild`) and is provable with a throwing `ecRun`.

Alternatives considered:

- *`Apply.hs` call site.* Rejected: the exception escapes `runEnsure` before `recordEnsure`, so `prepare` re-runs the ensure on a worker and raises again.
- *Guard in `Spine.runEnsure`.* Covers Spine's floor discovery and works with the existing fakes, but leaves the node-gyp bootstrap on a worker uncovered and sits far from the failure.
- *Convert in `productionCommandRunner`.* Changes behavior for every caller (git, `ebuild`, `egencache`) and misses non-process exceptions.
- *Both Spine and `Ensure.hs`.* More coverage for two layers to keep consistent; the backstop already makes the Spine-only cases loud.

### 3. All synchronous exceptions, not only `IOException`

The rule that a failed ensure never skips bun-bin's commit must not depend on the exception type. A non-IO exception (a partial function, a lock-reentry bug) is therefore also reported as a failed ensure. The message carries `displayException`, so a bug stays identifiable in the output.

### 4. Message text

`ensureFailedMessage` already prefixes every ensure failure with `failed to ensure materialize image:`. The converted failure reuses it with the exception text after it. The panel row is truncated to 60 characters by `shortApplyReason`; the full text stays in the outcome. No new vocabulary.

### 5. Tests

| Test | File | Proves |
|------|------|--------|
| Conversion: `ecRun` throws; both entry points; also the override-tag path | `test/Test/Ensure.hs` | an exception becomes `Left` with the prefix and the error text |
| Async passthrough: `ecRun` blocks, the action is timed out or cancelled | `test/Test/Ensure.hs` | an asynchronous exception is not converted |
| Delayed bun-bin commit raises | `test/Test/Waves.hs` | the exception reaches the caller in bounded time |
| Fake `usdEnsureImage` raises | `test/Test/Waves.hs` | same, for the ensure call (a dependency that breaks its contract) |
| `testBunGatePassEnsureFails` (existing) | `test/Test/Waves.hs` | a failed ensure keeps bun-bin's commit |

The two integration tests start from the `testBunGatePassEnsureFails` shape (bun-bin and ralph-tui, 2 jobs), not the three-package overlap fixture, so they do not inherit the `gateGrok` deadlock constraints that handoff A documents. They bound the run with `race` against a delay, fail with a clear "update hung" message on timeout, and catch only the injected `userError` (`try @IOException`), never `SomeException`, so tasty's own timeout is not swallowed. Each new test is first run on `8469408` and must fail: the unit test by exception, the integration tests by timeout.

## Risks / Trade-offs

- [The two-package fixture may not hang on `HEAD`] → Run it first on `HEAD`. If it does not hang, switch to the three-package overlap shape with `gateGrok` and its 2 jobs.
- [All-synchronous conversion labels a bug as a failed ensure] → The message includes the exception text; the exception type is visible in it.
- [An interrupt arriving inside the helper] → The helper rethrows every `SomeAsyncException`; the async test covers it.
- [A crash from the pool leaves renamed, uncommitted ebuilds and holds nothing] → Same as a worker exception today; the next run's dirty-path check reports it. Check what `aeInFlight` holds when `concurrently_` cancels a worker mid-gate, and do not claim more than that in docs.
- [Signing agents on a crashed run] → Parent-death supervisors should end them. Confirm by killing a run on an uncaught exception and checking for leftover agents before claiming it.
- [Spine floor discovery and the `Apply.hs` ensure-only path can still raise] → They end the run loudly through the backstop instead of hanging. Not converted here.
- [The converted failure hides the exception type from tasty-level tests of deps that raise] → The two integration tests deliberately use raising fakes; they test the backstop, not the conversion.

## Migration Plan

None. No configuration or on-disk format changes. Rollback is a revert of the two source files.

## Open Questions

- How does a `Left` from the ensure-only path at `Apply.hs:297` reach the operator today? It is discarded by `void` there. It does not affect this change and can be traced separately.
- Should the Portage tools image ensure (`ensureToolsImage`) get the same conversion? It is not wired into the apply pool's ensure thread, so it cannot cause this hang; a separate decision.
