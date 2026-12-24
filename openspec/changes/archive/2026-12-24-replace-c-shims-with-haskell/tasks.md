# Tasks

## 1. Run metrics

- [x] 1.1 Add `src/Metrics/Rusage.hsc` with `getRusage` (design D2), expose it, and use it in `Metrics.Recorder`. Replace the page-size import in `Metrics.Sampler` with `getpagesize`. Delete `cbits/rusage.c` and its `c-sources` line. Verify that `just test Metrics` passes and that the `rusage` object in the run footer keeps its keys.
- [x] 1.2 Add tests to `test/Test/Metrics.hs` for CPU time, for the process and its children, and for peak memory (design D4). Verify that they pass 20 times in a row, alone and with the whole Metrics group, and that swapping user and system time in `getRusage` makes one fail. Restore the code afterwards.

## 2. Terminal size

- [x] 2.1 Add `src/CLI/TerminalSize.hsc` with `windowSize` (design D2), expose it, and call it for standard error in `CLI.Progress`. Delete `cbits/terminal.c` and its `c-sources` line. Verify that `just test Progress` passes.
- [x] 2.2 Add tests to `test/Test/Progress.hs` for a pseudo-terminal of 41 rows and 133 columns, a pseudo-terminal with no size, and `/dev/null` (design D4). Verify that they pass, and that swapping rows and columns in `windowSize` makes one fail. Restore the code afterwards.
- [x] 2.3 Run `just build-release` and `scripts/test-progress-terminal`. Verify that the script passes, which covers resizing a real terminal.

## 3. Nice and I/O priority

- [x] 3.1 In `src/Process/Priority/Apply.hs`, replace the five shim imports with the bindings from design D1 and read `errno` as in D3. Delete `cbits/ioprio.c` and the `c-sources` field. Verify that `just test Priority` passes, including the tests that use the real calls.
- [x] 3.2 Take the priority constants listed in design D1 from their headers, and rewrite `decodeIoprio` and `encodeIoprio` to use them. Add the expected numbers from D4 to the round-trip test. Verify that `just test Priority` passes and that none of those constants is still typed in.

## 4. Remaining constants

- [x] 4.1 In `src/Update/GpgAgent.hs` and `src/Update/SshAgent.hs`, import `prctl`, `ioctl`, `PR_SET_PDEATHSIG` and `TIOCGDEV` through `capi` (design D1). Verify that `just test Gpg` and `just test Ssh` pass, including the pseudo-terminal test and the tests that kill a supervisor.
- [x] 4.2 In `src/Update/FileLock.hs`, import the four `LOCK_` constants through `capi` and keep `flock` as `ccall interruptible`. Verify that the full `just test` passes, since the lock is used by several groups.
- [x] 4.3 Check that the rule holds everywhere. Verify that `git grep -n 'foreign import' -- src app` shows only the forms in design D1, that every `value` import says `unsafe`, and that no `mndz_` C symbol is left in `src/`.

## 5. Gate inputs and documentation

- [x] 5.1 Remove `cbits` from `workspaceCacheInputs` and `c-sources` from its comment in `.config/hk.pkl`. Verify that `git ls-files '*.c' '*.h'` prints nothing, that `git grep -nE 'cbits|c-sources' -- ':!openspec'` finds only the new rule in `CONTRIBUTING.md`, and that editing a file under `src/` still reruns the build step.
- [x] 5.2 Update `CONTRIBUTING.md`: remove `cbits/` from the reused-results table and the project layout, and add the rule for calling C (design D5). Verify it against both `project-docs` requirements in this change.

## 6. Final checks

- [x] 6.1 Run `openspec validate replace-c-shims-with-haskell --strict` and `just check`. Verify that both pass and that `git status --short` shows no leftover from the temporary edits.

## Workflow follow-up

- At archive, sync the deltas into the living specs.
- `fail-gate-on-warnings` can start once this change is committed.
