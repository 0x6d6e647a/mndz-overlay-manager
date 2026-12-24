# Tasks

## 1. Confirm the starting point

- [x] 1.1 Confirm that `replace-c-shims-with-haskell` is committed and archived. Verify that `openspec list --json` no longer lists it, that `git ls-files '*.c'` prints nothing, and that `git status --short` shows only the directories of open changes.
- [x] 1.2 Compare the MODIFIED requirement in this change with its current text in `openspec/specs/git-hooks-quality-gates/spec.md`, and rebase it if it moved. Verify that the only differences are the ones this change intends and that `openspec validate fail-gate-on-warnings --strict` passes.

## 2. Reshape the two types

Change no test assertion in this group.

- [x] 2.1 In `src/Update/Apply/Plan.hs`, split `PlannedWork` into `DepsWork` and `ChannelsWork` payloads and drop the `pgRemote` label (design D3). Update the matches in `Update.Apply`, `Update.Apply.Rebuild`, `Update.Spine` and `Update.Materialize.Floors`, and the test values. Make the `mkDepsWork` helper in `test/Test/DiskSpace.hs` return a `DepsWork`. Verify that `just test` passes and that `DiskSpace.hs` no longer reports a record update that can fail.
- [x] 2.2 Make `applyDepsAndAssetsFromPlan` take one `DepsWork` in place of its eight plan arguments, and update both callers. Verify that each caller names every field, that `applyNeedsWork` still reports `pdRefused` after the call, and that `just test Integration` passes.
- [x] 2.3 Replace the two `GitOps` constructors with one record and an optional `CandidateOps` (design D4). Update production, the matches in `Commit.hs`, `GitMv.hs`, `OverlayWrite.hs` and `Prune.hs`, and the 41 test stand-ins. Verify that the three checks named in D4 still run only when `goCandidate` is set, and that `just test` passes.

## 3. Fix the warnings

- [x] 3.1 Set the warning set in `common warnings`, add `cc-options: -Wall -Wextra` to the library, and remove `-Wno-unused-imports` from the test suite (design D1). Run `just clean release` and `just build-release`. Record the number of warnings per flag in this file, and explain any difference from the table in the design.
  - Clean optimized release build after `replace-c-shims-with-haskell` and group 2: `-Wunused-imports` 864 (862 in 27 test files, 842 of them in 15 files, and 2 in `app/Main.hs`), `-Wincomplete-record-selectors` 21 (15 in `CheckPlan.hs`, 4 in `CLI.hs`, 2 in `Policy.hs`), `-Wname-shadowing` 2, `-Wtype-defaults` 1, `-Wunused-top-binds` 1 (`fsManifest`), `-Wunused-local-binds` 1 (`srcDir`), and `-Wunused-packages` 3 dependencies. `-Wcompat`, `-Wredundant-constraints` and the C compiler report nothing.
  - One difference from the design's table: the record update that can fail in `DiskSpace.hs` is gone, because task 2.1 removed it.
- [x] 3.2 Remove `optparse-applicative` and `toml-parser` from the executable's dependencies and `QuickCheck` from the test suite's. Verify that the build reports no unused package.
- [x] 3.3 Remove the unused imports from the test files and `app/Main.hs`, repeating until none is reported. Verify that `git diff` for the test files in this task changes import lines only, and that `just format` has run.
  - 13 of these files then no longer needed `PatternSynonyms`, which hlint reported in task 4.3. That pragma was removed as well.
- [x] 3.4 Replace the 21 unsafe field reads in `CheckPlan.hs`, `CLI.hs` and `Policy.hs` with matches on the constructor (design D5). Verify with one temporary wrong value that the assertion fails and shows the value, then restore it.
- [x] 3.5 Fix the remaining warnings: the defaulted type in `statsHit`, the two shadowed names, `fsManifest` and `srcDir`. Verify that `just clean release && just build-release` prints no warning and that `just test` passes.

## 4. Turn on the gate

- [x] 4.1 In `scripts/with-flavor`, add `-Werror -optc-Werror` and `--hsc2hs-options=--cflag=-Werror` to the release flavor and update the header comment. Verify with `--dry-run` that only the release flavor has them. Then run `just clean release && just build-release` and verify that it passes.
- [x] 4.2 Verify that the gate catches each kind of warning. Add one at a time, and restore the file after each: an unused import in a test module, an exported `capi` import of `siginterrupt` from `signal.h`, which glibc marks deprecated, a `#warning` line in `src/Update/DiskSpace/StatVfs.hsc`, a dependency nothing uses, and an unsafe field read. Each must fail `just build-release` twice in a row and name its source. With the unused import in place, `just test Unit` must print the warning and still run the tests.
- [x] 4.3 Add `.config/hlint.yaml` with the `OPTIONS_GHC` restriction, pass it to the hlint step in `.config/hk.pkl`, and add it to that step's cache inputs (design D6). Verify that `just hlint` passes, that it fails on a temporary `-Wno-unused-imports` pragma and on a temporary default-hint violation, and that editing the file reruns the step.
- [x] 4.4 Add `-Wall -Werror` to the `ghc` call in `scripts/test-progress-terminal`. Verify that the script passes, and that a temporary unused import in `scripts/ProgressProbe.hs` stops it before tmux starts.
- [x] 4.5 Update `CONTRIBUTING.md`: the warning policy, the build and lint rows of the pipeline table, the flavor table, the configuration file table, the reused-results inputs, and the failure table. Update `AGENTS.md` with the rule to fix warnings and not suppress them. Verify both against the `project-docs` requirements in this change, and that `AGENTS.md` does not list the flags.

## 5. Final checks

- [x] 5.1 Run `openspec validate fail-gate-on-warnings --strict` and `just check`. Verify that both pass and that `git status --short` shows no leftover from the temporary edits.

## Workflow follow-up

- At archive, sync the deltas into the living specs.
- `fix-autolith-lode-packaging` can start once this change is committed.
