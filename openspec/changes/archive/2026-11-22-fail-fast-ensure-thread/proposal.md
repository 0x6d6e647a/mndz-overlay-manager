# Proposal

## Why

`update` can hang forever, silently, when the image-ensure step raises an exception instead of returning a failure. `runAdmitPool` runs the package workers and the ensure thread together. The workers leave only when every package has finished. The ensure thread is the one that finishes the packages waiting on the image, and it is only awaited after every worker returns. If it dies, nobody finishes them, the workers block, and the process sits idle with no output. GHC's deadlock detector does not fire because the blocked threads are still reachable.

This is reproduced on `8469408` in a scratch copy: an image ensure that raises hangs the run, and so does a delayed signed bun-bin commit that raises. A real `update` can reach it. The ensure path has no exception handler of its own, and a failed `docker` spawn, a sidecar read error, or a gpg or git file error raises instead of returning `Left`. The exception is a plausible cause of the 7.5 hour idle `just check` hang seen in the Waves flake investigation. It is not proven to be that cause.

The project already says unexpected failures must not abort the process (`update-apply`: missing template or donor, and incoherent overlay observation), and that a failed ensure must not skip bun-bin's delayed signed commit. An ensure that raises breaks both rules.

## What Changes

- **Fail-fast pool.** `runAdmitPool` runs the ensure thread and the workers so that an exception from either one cancels the other and ends the update with the original exception. A hang becomes an immediate failure.
- **Ensure never raises.** Both production ensure entry points, `ensureMaterializeImage` and `ensureNodeGypBootstrap`, turn any synchronous exception into the existing `Left` failure, with the same `failed to ensure materialize image:` prefix as other ensure failures. Asynchronous exceptions (interrupts, cancellation) are never converted.
- **Spec requirements.**
  - `ensure-materialize-image`: an unexpected error while ensuring is a failed ensure, with the same consequences as any failed ensure (full-path units hard-fail, other packages continue, bun-bin's delayed commit still happens).
  - `update-apply`: an unexpected failure in the apply phase ends the update instead of leaving it waiting.
- **Tests.** A unit test for the conversion (both entry points), a unit test that an asynchronous exception is not converted, and two integration tests that an unexpected failure on the ensure thread ends the update in bounded time. The integration tests must fail by timing out on `8469408` before the fix.
- **Changelog.** One operator-facing line.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `ensure-materialize-image`: adds a requirement that an unexpected error raised while ensuring is reported as a failed ensure, not as an uncaught exception.
- `update-apply`: adds a requirement that an unexpected failure during apply ends the update promptly with the error, and never leaves the update waiting for packages that can no longer be admitted.

## Impact

- **Code:** `src/Update/Apply.hs` (`runAdmitPool`, the pool's thread structure and its imports) and `src/Update/Materialize/Ensure.hs` (the two entry points and one shared helper). No change to `src/Update/Spine.hs` or `app/Main.hs`.
- **Tests:** `test/Test/Ensure.hs`, `test/Test/Waves.hs`.
- **Operator-visible behavior:** an ensure that raises now reports a failed ensure and the run continues for independent packages. An unexpected failure elsewhere in the pool ends the run with that error instead of hanging. Nothing changes when no exception is raised.
- **Docs:** `CHANGELOG.md`. `README.md` and `CONTRIBUTING.md` need no change unless the failed-ensure message text is documented there. `tasks.md` checks that.
- **Quality gates:** test code is in the stan and weeder HIE tree, so ormolu, hlint, stan, and weeder must stay green.
- **Evidence:** the spike and the validated patch live in the wiki handoff `waves-flake-b-ensure-exception-propagation-handoff.typ` and its `waves-flake-evidence/` directory, outside this repository.

## Non-goals

- Wrapping the delayed bun-bin signed commit. It raises only on a file or process error that the commit path already reports as `Left`. An exception there is handled by the fail-fast pool, not converted.
- Holding in-flight units when a non-interrupt exception ends the run. `holdInterrupted` stays wired to asynchronous exceptions only, so the dirty-overlay preflight still catches the leftover state on the next run.
- A watchdog or per-call timeout on the ensure thread. A pure stall has no evidence and is a different failure mode.
- A tasty `--timeout` or any other change to test gates (handoff C).
- Converting exceptions in Spine's floor discovery, or in the `Apply.hs` ensure-only path that discards the ensure result. Both stay loud through the fail-fast pool.
- Changing the CommandRunner's behavior for other callers (git, `ebuild`, `egencache`).
