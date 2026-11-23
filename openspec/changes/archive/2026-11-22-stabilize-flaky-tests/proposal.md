# Proposal

## Why

`just check` runs the tasty suite three times (Overall, Unit, Integration) and intermittently fails on tests that are wrong, not on product code. A soak of the pristine tree at `8469408` failed the Waves group in about 14.5% of runs (29 of 200) and `-p Integration` in about 19% (91 of 480). The causes are all in test fakes, fixtures, and test process setup:

- The overlap test's fake commit blocks on an `MVar` while the real code holds the overlay lock that another package's `egencache` step needs, so two jobs deadlock (a pure lock-order race, proven by trace).
- Every Waves test, and every parallel test process, shares one hardcoded run id, so one test's success cleanup deletes the run root another test is using.
- The test process never owns its temp root: one full-suite run leaves about 93 run roots in the real `/tmp/mndz/overlay-manager`, so `just check` leaks about 280, and the directory held 11,634 entries when this was written.
- `testReadyOrder` and `testWaitStatuses` use a span-start hook or a short sleep as "the other side is now waiting", which is not a handshake and fails about 1 in 600 and 1 in 480 under load.

Flaky gates erode trust in `just check` and hide real regressions. The fixes are small, test-only, and were already built and soaked in a scratch copy.

## What Changes

- **Overlap test deadlock.** Move the wait out of the fake commit and into the fake ebuild runner for `grok-build-bin`, which holds neither the tree lock nor the overlay lock. The test keeps 2 jobs, and a comment records why.
- **Fresh run id in the Waves spine.** `baseSpine` takes a fresh run id per test instead of the shared literal.
- **One temp root per test process.** `test/Main.hs` points `TMPDIR` at a short per-process directory once, before any test runs and only on the path that is not a re-entered probe, and removes it when the suite exits. This stops run roots leaking into the real `/tmp` and keeps `AF_UNIX` agent socket paths under the length limit.
- **`testReadyOrder` handshake.** The first step announces that it holds the slot, and the test waits for that before queueing anything else.
- **`testWaitStatuses` handshake.** The test waits for the gate's "waiting at gate" status before releasing the dependency, instead of sleeping 30 ms.
- **Gastown gate paths.** `test/Test/Gastown.hs` stops using fixed `/tmp/gastown-gate-*` paths and uses the process temp directory.
- **Contributor docs.** `CONTRIBUTING.md`'s Tests section says the suite runs with its own temp directory and removes it on exit. `project-docs` gains a requirement that contributors can find this.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `project-docs`: adds a requirement that `CONTRIBUTING.md` documents how the test suite isolates its temporary directory, so contributors know where run roots and fixtures go during a test run and that nothing is left in the real temp root.

## Impact

- **Code:** `test/Main.hs`, `test/Test/Waves.hs`, `test/Test/CLI.hs`, `test/Test/Gate.hs`, `test/Test/Gastown.hs`. No change under `src/`, and no change to operator-visible behavior.
- **Docs:** `CONTRIBUTING.md` (Tests section), `openspec/specs/project-docs/spec.md` through the delta.
- **Quality gates:** the test code is in the stan and weeder HIE tree (`dist/release/hie/test`), so ormolu, hlint, stan, and weeder must stay green.
- **Evidence:** the validated hunks and the load harness live in the wiki handoff `waves-flake-a-test-stabilization-handoff.typ` and its `waves-flake-evidence/` directory, outside this repository.

## Non-goals

- The `src/` ensure-thread hang and its regression test (handoff B).
- A tasty `--timeout` or any gate change (handoff C).
- The other short-sleep ordering barriers (about 14 among 58 `threadDelay` sites). They are tracked as a follow-up and are not changed without a failing soak.
- Deleting the existing entries in `/tmp/mndz/overlay-manager`. They mix leaked test roots with run roots that real `update` runs retained on purpose after hard-fails.
- Per-test cleanup of run roots. Hard-fail retention is required by `temp-workspace`.
- Any change to product behavior or to the `temp-workspace` spec.
