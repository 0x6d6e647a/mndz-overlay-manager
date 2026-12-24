# Tasks

Repeated runs use the test binary under `dist/coverage-dev/`, built by `just coverage`, because the failure rates in the design were measured on it. Set `HPCTIXFILE` to a scratch path for them, so that they do not change the coverage data.

## 1. Release locks at once

- [x] 1.1 Compare the MODIFIED requirement in this change with its current text in `openspec/specs/smoke-compile-cache/spec.md`, and rebase it if it moved. Verify that the only difference is the new scenario and that `openspec validate fix-fork-descriptor-races --strict` passes.
- [x] 1.2 Add the test from design D2 to `test/Test/CheckCache.hs`, next to `testSharedBlocksExclusive`. Verify that it fails on the current code because the lock is still held, and that it fails in each of five runs.
- [x] 1.3 In `src/Update/FileLock.hs`, add the helper that unlocks and then closes, and use it in all three places that close a lock descriptor (design D1). Verify that the test from 1.2 passes, that `closeFd` appears only in the helper, and that the `CheckCache`, `GentooTree`, `SmokeCompileCache`, `SmokeRun` and `Gate` groups pass.
- [x] 1.4 Run the `Gate` group 100 times in parallel mode, without `-j1`. Verify that no run fails. Before the fix, 10 of 100 did.

## 2. Write test programs through a child

- [x] 2.1 In `test/Test/Support.hs`, add the base helper from design D3 and build `installStub` on it. Replace `stub` in `test/Test/Priority.hs` with `installStub`. Verify that the `Priority`, `Gpg` and `Ssh` groups pass and that no code writes a `.src` file.
- [x] 2.2 Use the helper for every `writeExecutable` call in `test/Test/SmokeDefinitions.hs` and for both signer programs in `test/Test/Git.hs`, and remove `writeExecutable`. Remove imports that are no longer used by hand, because the test suite hides that warning. Verify that the `SmokeDefinitions`, `Git`, `GatedPublish`, `Claude channels` and `Materialize` groups pass, and that no assertion changed.
- [x] 2.3 Trace one full suite run with `strace -f`, recording `openat`, `creat` and `execve`. Count a process as a child once it has called `execve`. Verify that no program run from under the temp root was opened for writing by the test process. Before the change, 38 were.

## 3. Remove the retry in the GPG cleanup

- [x] 3.1 Make `killSessionAgentWith` in `src/Update/GpgAgent.hs` run `gpgconf` once and ignore a failure (design D4). Verify that the `Gpg` group passes and that `src/` no longer mentions "Text file busy".

## 4. Fix the other random test failures

- [x] 4.1 Move the four tests that change the environment into a group that runs before all others (design D5). Verify that no other test calls `setEnv` or `unsetEnv` in the test process, that the suite still has the same tests, and, by logging `unsetenv`, `putenv` and process starts in one full run, that the last environment change comes before the first test outside the group.
- [x] 4.2 In `newAlertProbe` in `test/Test/Gpg.hs`, install the handler that counts the stop before the loop reports that it runs (design D6). Verify that the `Gpg` group passes.
- [x] 4.3 Give the three tests in `test/Test/Metrics.hs` that search for a leftover `sleep` a command that only their run uses (design D7). Verify that they pass while an unrelated `sleep` with each old value runs, and that this process survives.
- [x] 4.4 In `testResize` in `test/Test/Progress.hs`, report a frame only after the panel has finished its draw (design D8). Verify that both resize tests pass with and without a 5 ms pause after the draw, and that no assertion changed. With the pause, the old test fails every time.
- [x] 4.5 Raise the limit in `testStopNoticeStalledPanel` to 1 second (design D9). Verify that the test passes, and that it fails with its own message when the notice waits for the stalled draw.

## 5. Final checks

- [x] 5.1 Run the full suite 20 times, one run at a time, as the gate does. Verify that no run fails. Before the change, 3 of 15 did. If one fails, find the cause before going on, even if the test is not one of those named in the design.
- [x] 5.2 Run `openspec validate fix-fork-descriptor-races --strict` and `just check`. Verify that both pass.

## Workflow follow-up

- At archive, sync the delta into the living spec.
- `fail-gate-on-warnings` starts once this change is committed, then `fix-autolith-lode-packaging`.
