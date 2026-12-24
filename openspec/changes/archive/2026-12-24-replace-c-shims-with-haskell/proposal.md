# Proposal

## Why

The library bundles 89 lines of C in `cbits/` for eight small system calls. Haskell can make all of them at no measurable cost, so the project carries a second language, with its own warnings and tooling, for no benefit. Some existing bindings also hard-code numbers from C headers. One of them, the request that finds the controlling terminal for GPG prompts, has a different value on ppc64le, so that lookup cannot work there.

## What Changes

- **No C sources.** The three files in `cbits/` are replaced by Haskell bindings with the same behavior, and the `.cabal` file no longer lists C sources.
- **Constants come from headers.** The bindings for parent-death signals, terminal lookup, file locks, and nice and I/O priority take their constants from the C headers and no longer type them in. This corrects the ppc64le terminal request.
- **Tests that check values.** New tests compare the recorded CPU time and peak memory with what the kernel reports elsewhere, and check the terminal size against a terminal of known size. Until now a wrong number would have passed.
- **A written rule.** `CONTRIBUTING.md` says how Haskell code calls C, and that adding a C source needs a design decision.
- **Gate inputs.** `cbits/` leaves the inputs that decide whether a passing quality step is reused.

## Non-goals

- A gate step that rejects C files. The rule and the visible `.cabal` edit are enough for a rare case.
- C static or dynamic analysis. gcc's analyzer, clang's analyzer and clang-tidy found no bugs in the current files, and no C remains to analyze.
- Compiler warning flags. They belong to `fail-gate-on-warnings`.
- Validating the manager on ppc64le hardware.
- Any change to the CLI, the configuration, or the run metrics format.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `git-hooks-quality-gates`: the build, coverage, Stan and weeder steps no longer treat `cbits/` as an input.
- `project-docs`: `CONTRIBUTING.md` documents how Haskell code calls C.

The terminal lookup fix needs no spec change. `gpg-sign-readiness` already requires the controlling terminal's device node.

## Impact

- **Removed**: `cbits/ioprio.c`, `cbits/rusage.c` and `cbits/terminal.c`.
- **New modules**: `src/Metrics/Rusage.hsc` and `src/CLI/TerminalSize.hsc`, both exposed so that the tests can import them.
- **Edited modules**: `src/Process/Priority/Apply.hs`, `src/Metrics/Recorder.hs`, `src/Metrics/Sampler.hs`, `src/CLI/Progress.hs`, `src/Update/GpgAgent.hs`, `src/Update/SshAgent.hs` and `src/Update/FileLock.hs`.
- **Tests**: `test/Test/Metrics.hs`, `test/Test/Progress.hs` and `test/Test/Priority.hs`.
- **Build and docs**: `mndz-overlay-manager.cabal`, `.config/hk.pkl` and `CONTRIBUTING.md`. No new package dependency. The build needs the kernel header `linux/ioprio.h`.
- **Order**: this change lands before `fail-gate-on-warnings`, whose artifacts assume that no C sources remain.
