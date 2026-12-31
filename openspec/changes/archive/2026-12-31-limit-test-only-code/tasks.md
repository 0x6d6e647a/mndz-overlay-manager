# Tasks

## 1. Confirm the starting point

- [x] 1.1 Compare the MODIFIED requirements in this change with their current text in `openspec/specs/git-hooks-quality-gates/spec.md`, and rebase them if they moved. Verify that the only differences are the ones this change intends, and that `openspec validate limit-test-only-code` passes with no warning except the one about the length of "Blocking quality pipeline", which was already that long.
- [x] 1.2 If `src/`, `app/` or `test/` changed since 85bc827, run `just build-release`, and then weeder with `.config/weeder.toml` on `dist/release/hie/lib` and `dist/release/hie/exe` only. Verify that it exits with 228 and compare the names with the 95 in the design. Record the number here. If a new name belongs to a group over 20 lines, stop and ask the user. *Result: no source changed since 85bc827; weeder exits with 228 and reports 95 names on the existing release build.*

## 2. Delete what nothing needs

- [x] 2.1 Delete `inspectMaterializeImage` and `missingImageMessage` from `src/Update/Process/Docker.hs`, and `testInspectMissingMessage` with its entry from `test/Test/Ensure.hs`. Verify that `grep -rn 'inspectMaterializeImage\|missingImageMessage' src app test` finds nothing, that `just build-release` passes without a warning, and that `just test Ensure` still runs "override missing hard-fails without build".
- [x] 2.2 Remove the fields `ssName` and `peNetJobs` and every place that sets them (design D7). Verify that `grep -rnw 'ssName\|peNetJobs' src app test` finds nothing, that `just build-release` passes without a warning, and that `just test` passes.

## 3. Write the check

- [x] 3.1 Add `ghc ^>=9.10` to the test suite, and `TestOnlyCode` and `Test.TestOnlyCode` to its modules. Create `scripts/TestOnlyCode.hs` as an executable script with the header from design D5 and the reader for HIE files (design D1). Verify with a test that compiles a small module and reads it back. It expects the right first and last line for a function with two equations and a comment between them, one with `where`, an operator, a pattern binding with two names, and a definition from a splice. It also expects the references between them.
- [x] 3.2 Implement the groups and the limit (design D2). Verify with tests on plain data: 20 lines pass and 21 fail, a chain of ten 15-line definitions is one group of 150, two unrelated definitions of 15 lines pass, two definitions that share a third one are one group, and a binding whose two names are both reported counts once.
- [x] 3.3 Implement the command: run weeder, follow its exit status, look up every position, and print the pass line or the message from design D4. Verify with tests that use a stand-in for weeder in a temporary root: a pass on exit 0, a pass and a failure on exit 228, two groups in one run with the longer one first, the name of the test file next to the group, weeder's own message on another exit status, an unreadable line, a position without a definition, and a missing `.tools/bin/weeder` that names `scripts/install-dev-tools`. One test calls `main`.
- [x] 3.4 Build the program of 957d533 in a copy outside the repository (`git archive 957d533`, then `scripts/with-flavor release -- build exe:mndz-overlay-manager`, while nothing else is building), and run the script on it with `--root`. Verify that it fails and reports groups of 280, 144, 26 and 22 lines and no others. Save the 116 definitions as `test/fixtures/test-only-code/957d533.tsv` with a header line, and add a test that expects the same four groups from that file. Record the result here and delete the copy. *Result: 116 names; the check fails with groups of 280, 144, 26 and 22 lines and no others. The next one has 16.*
- [x] 3.5 Run `just format`, `just hlint`, `just stan` and `just weeder`. Verify that all pass and that `.config/weeder.toml` is unchanged.

## 4. Add the step to the gate

- [x] 4.1 Add the `test-only-code` step after `weeder` in `.config/hk.pkl` (design D3), name it in the comment about workspace steps, and let the `weeder` recipe in `justfile` run both steps. Verify that `hk validate` passes, that `just weeder` runs both steps, and that the check passes with a largest group of 16 lines. Record the time the step takes here. *Result: 93 names in 85 groups, the largest with 16 lines. The step takes 2.4 s, weeder included.*
- [x] 4.2 Update `CONTRIBUTING.md`. Add a section "Code that only tests reach" with the limit, what forms a group, how length is counted, the three ways out, what the check cannot see, and what needs the user's decision. Update the configuration file table, the pipeline table, the sentences and tables that name the steps with reused results, the clean tree paragraph, the note on fresh HIE files, the failure table and the project layout. Verify it against the `project-docs` requirements in this change, and that `grep -n -i 'weeder' CONTRIBUTING.md` shows no list of steps without the new one.
- [x] 4.3 Add the rule on test-only code to `AGENTS.md`, next to the rule on coverage floors, and name the new step where the file lists what reads HIE files. Verify it against the `project-docs` requirements in this change, and that it does not repeat the limit.

## 5. Check the gate end to end

- [x] 5.1 Add a temporary library function of 21 lines that only a test calls, and run `just check` on a terminal. Verify that weeder passes, that the `test-only-code` step fails, and that hk shows the whole message with the function and the test file. Shorten the function to 20 lines and verify that `just weeder` passes. Then restore the files.
- [x] 5.2 Run `just check` twice. Verify that the second run reports the `test-only-code` step as previously passed. Change only a file under `openspec/` and verify that the step is still reused.
- [x] 5.3 Run `openspec validate limit-test-only-code` and `just check`. Verify that the change is valid with no warning except the one in 1.1. Verify that `just check` passes without a lowered coverage floor and without a new exception for stan, weeder, coverage or compiler warnings, and that `git status --short` shows no leftover from the temporary edits.

## Workflow follow-up

- At archive, sync the deltas into the living specs and check that "All seven steps are blocking" is in `git-hooks-quality-gates`.
- The next change renames `Update.Go.Plan` and `Update.Go.Lanes`.
