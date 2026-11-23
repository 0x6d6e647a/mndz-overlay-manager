# Tasks

Soaks use the harness `waves-flake-evidence/load.sh` and `classify.sh` from the wiki handoff `waves-flake-a-test-stabilization-handoff.typ`, on the `coverage-dev` test binary built with `scripts/with-flavor coverage-dev -- build all`. Each process gets its own `HPCTIXFILE` and the run uses a scratch `TMPDIR` outside the repository, at `nice -n 19`, one soak at a time. Stop runs by recorded pid, never `pkill -f`. Line numbers in the handoff are as of `8469408`; check them before editing.

## 1. Baseline on the pristine tree

- [x] 1.1 Build the `coverage-dev` binary from `8469408` in a scratch copy that has `test/fixtures` and `src`, and reproduce at least one Waves failure with the harness; verify `classify.sh` reports a flake-1 deadlock or a run-root exception.
- [x] 1.2 Run 30 sequential full-suite runs at `nice -n 19` on the pristine binary; verify the failure count and categories are recorded in the change notes as the gate-level baseline.
- [x] 1.3 Count entries in the real `/tmp/mndz/overlay-manager` before and after one pristine `just check`; verify the growth is recorded as the leak baseline.

## 2. Waves run id and per-process temp root

- [x] 2.1 Make `baseSpine` in `test/Test/Waves.hs` take a fresh `newRunId` instead of the shared literal; verify `just test Waves` passes and that no Waves assertion referenced the fixed id.
- [x] 2.2 In `test/Main.hs`, create one short-named directory with `withSystemTempDirectory`, set `TMPDIR` to it once inside the non-probe branch, and run `defaultMain` there; verify the probe re-entry paths do not set it and `just format` leaves the file clean.
- [x] 2.3 Measure the longest `AF_UNIX` socket path under the per-process root (the `gpg-home` agent sockets); verify it is below 108 bytes, and that the `Gpg` and `Waves` signing tests pass without relying on gpg's `/run/user` fallback.
- [x] 2.4 Run the Waves group soak (600 loaded runs); verify 0 failures and an empty scratch `TMPDIR` afterwards.

## 3. Overlap test deadlock

- [x] 3.1 Gate grok-build-bin in the fake `usdEbuildRunner` of `testOverlapCommitSkipsPrompt` instead of in the fake commit, with the comment from design D1 at the gate; verify the five existing assertions are unchanged and the test passes.
- [x] 3.2 Run the overlap test alone under load (480 runs); verify 0 failures.

## 4. Handshake races

- [x] 4.1 Add the delay-injection spike for `testReadyOrder` and confirm the unfixed test fails; then make the first step announce it holds the slot and have the test wait for that before queueing; verify the spike fails before the fix and passes after, and 100 isolated runs pass.
- [x] 4.2 Add a delay-injection spike for `testWaitStatuses` and confirm the unfixed test fails; then signal an `MVar` from the `grStatus` callback on "waiting at gate for dev-util/codex" and wait for it before `ghTerminal`; verify the spike fails before the fix and passes after, and 100 isolated runs pass.

## 5. Gastown temp paths

- [x] 5.1 Replace the fixed `/tmp/gastown-gate-*` paths in `testNoWrite` and `withCopied` (`test/Test/Gastown.hs`) with `withSystemTempDirectory`; verify the Gastown group passes and leaves nothing in the scratch `TMPDIR`.
- [x] 5.2 Run the Gastown group soak under load; verify 0 failures.

## 6. Documentation and spec

- [x] 6.1 Add one sentence to `CONTRIBUTING.md`'s Tests section saying the suite sets its own `TMPDIR`, removes it when the run ends, and that a killed run can leave behind only that one directory; verify it matches the `project-docs` delta scenarios.
- [x] 6.2 Run `openspec validate stabilize-flaky-tests --strict`; verify it exits 0.

## 7. Integration checks

- [x] 7.1 Run 10 sequential full-suite runs at `nice -n 19` on the candidate; verify 0 failures.
- [x] 7.2 Count entries in the real `/tmp/mndz/overlay-manager` before and after one `just check`; verify the count does not grow.
- [x] 7.3 Run `just check` a few times; verify it is green each time, including ormolu, hlint, stan, and weeder over the test HIE tree (`dist/release/hie/test`).
- [x] 7.4 Confirm nothing under `src/` changed and the handoff B hunk for `src/Update/Apply.hs` is not included; verify with `git diff --stat` that only `test/`, `CONTRIBUTING.md`, and `openspec/` changed.

## Workflow follow-up

- Archive the change after review with `openspec archive stabilize-flaky-tests -y`, without `--no-validate`; the delta merges into `project-docs`.
- Track the remaining short-sleep ordering barriers (about 14 among 58 `threadDelay` sites) as a follow-up; do not change them without a failing soak.
