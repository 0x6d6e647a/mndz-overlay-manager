# Tasks

## 1. Confirm the starting point

- [x] 1.1 Compare the MODIFIED and REMOVED requirements in this change with their current text in `openspec/specs/`, and rebase them if they moved. Verify that the only differences are the ones this change intends and that `openspec validate enforce-coverage-floors --strict` passes.
- [x] 1.2 If `src/`, `test/` or the package file changed since b3a3b68, run `just coverage` and merge its Unit and Integration files with `hpc sum --union`. Verify that Overall, without `Update.Apply.TestSupport` and `Paths_mndz_overlay_manager`, is at least 83.1% of expressions and 71.1% of alternatives. Verify that no module outside the list in design D4 is under 60%, and record the counts in this file. If either check fails, stop and ask the user.
  Result: nothing changed. The work started at b3a3b68 itself, so the counts and the noise range in the design apply.

## 2. Write the checker

- [x] 2.1 Add `hpc` and `Cabal-syntax ^>=3.12` to the test suite, `scripts` to its source directories, and `CoverageGate` and `Test.CoverageGate` to its modules. Create `scripts/CoverageGate.hs` as an executable script with the header from design D9, and with the parser for the floor file. Verify with tests that it accepts the example in design D8 and rejects each mistake in the D8 table, a missing file, a missing floor, and a module the package does not have, naming the file and, where there is one, the line.
- [x] 2.2 Implement the counts: read the coverage files, take the library modules only, and count expressions, alternatives and booleans per module and in total. Verify on the files from a real run that all three totals for Overall, Unit and Integration equal those of `hpc report`, and with a test that a mismatched module hash fails.
- [x] 2.3 Implement the checks and the suggestion rule (design D1 to D5 and D7) on exact counts. Verify with tests for each floor: just below, exactly at, and above. Also test exactly 1.0 point above and just beyond it, the suggested value in both cases of design D3 and D10, a module below 60% with and without an exception, an exception at 62%, 64.9% and 65%, a module without expressions, an unlisted module without coverage data, and a listed unscored module that has some.
- [x] 2.4 Implement the `hpc-filters` and `check` commands with `--root` and `--flavor`, the table, `coverage/summary.json`, the failure output and the record of the last pass (design D9 and D10). Verify with tests that run the commands in a temporary directory: two failures appear in one run on standard error, 82.998% prints as 82.99%, the change list ranks new untested code and deleted tested code, a missing record is reported, the record changes only when every check passes, and the `coverage-release` flavor passes below a floor and says why. One test calls `main` with a usage error.
- [x] 2.5 Run `just format`, `just hlint` and `just build-release`, then stan and weeder. Verify that all pass, that `.config/weeder.toml` is unchanged, and that `scripts/CoverageGate.hs` runs from another directory with `--root`.

## 3. Switch the gate over

- [x] 3.1 Add `.config/coverage.floors` with the three floors, the eight exceptions, the two excluded modules and the three unscored modules from design D4, D7 and D8, each with its reason. Verify that `scripts/CoverageGate.hs hpc-filters` accepts it and prints one include and two exclude arguments.
- [x] 3.2 Change `scripts/coverage` to the five steps in design D9: validate first, run `$2 == "Unit"` and `$2 != "Unit"`, merge, report, check. Remove both Python programs, `EXCLUDES`, `TEST_EXCLUDES`, the text reports and the `python3` requirement, delete only the outputs that are rebuilt, and rewrite the header comment. Verify that `just coverage` passes, that the two runs add up to the number of tests in `--list-tests`, and that Overall is within the noise range recorded in 1.2 or in the design.
- [x] 3.3 Verify that the script does not need Python: run `./scripts/coverage` with a `PATH` that has a failing `python3` first. Verify that `just coverage-release` passes and says that the floors apply to `coverage-dev`, also with a floor temporarily set to 99.
- [x] 3.4 Update the comments in `.config/hk.pkl` and `justfile` that describe the coverage step. Verify that `grep -rn -i 'phase 1\|phase-1\|not enforced' .config justfile scripts` finds nothing about coverage.

## 4. Update the documentation and living specs

- [x] 4.1 Update `CONTRIBUTING.md`. Add a "Coverage floors" section with what the floor file holds, what each check asks for, how to raise a floor, what needs the user's decision, and how to resolve a merge conflict. Update the configuration file table, the pipeline table, the note on gate percentages, the "three coverage runs" note, the level table, the report table, the failure table and the project layout. Remove the "Phase 1" paragraph and the statement that there is no floor file. Verify it against the `project-docs` requirements in this change, and that every command it names runs.
- [x] 4.2 Add the rule on coverage floors to `AGENTS.md`, next to the rule on compiler warnings. Verify it against the `project-docs` requirements in this change, and that it does not repeat the floor values.
- [x] 4.3 In `openspec/specs/test-coverage/spec.md`, edit two places directly (see the Migration Plan in the design). In the Purpose, replace "and coverage gate success without numeric floors" with "and committed coverage floors that the gate enforces". In "Suite exercises required product surfaces", delete the last paragraph, which begins with "Raising or reorganizing these tests", and the scenario "Floors remain unenforced after suite expansion". Verify with `git diff` that nothing else in the file changed, and that `openspec validate enforce-coverage-floors --strict` still passes.

## 5. Check the gate end to end

- [x] 5.1 Break each rule once, and restore the file after each. With `scripts/CoverageGate.hs check` on the saved reports, use temporary edits of the floor file for: a floor above the measured value, a floor more than 1.0 point below it, a removed exception, an exception for a module above 65%, an exception for an unknown module, and a removed unscored entry. Verify that each one fails, names its cause, and leaves `coverage/last-pass` unchanged.
- [x] 5.2 Run `just coverage` with a test group temporarily disabled so that Overall falls below a floor. Verify that it fails, that the HTML report exists, and that the list of changes names the modules that lost coverage. Then add a temporary failing test outside both groups in `test/Main.hs`, and verify that `just coverage` fails on it. Restore both.
- [x] 5.3 With a floor temporarily too high, run `just check` on a terminal. Verify that hk shows the failure message and stops there. Restore the file, and verify that the next `just check` reruns the coverage step instead of reusing a result.
- [x] 5.4 Run `./scripts/coverage` five times, one after the other. Verify that every run passes and that Overall stays within the ranges in the design, and record the counts and the duration of one run in this file.
  Result: five runs in a row passed, in a copy of the tree while `just check` ran next to it. Expressions 79631, 79634, 79639, 79635 and 79635 of 95734; alternatives 6075, then 6076 four times, of 8480. They took 44 to 61 s under that load. A run on the idle machine takes 36.5 s.
- [x] 5.5 Run `openspec validate enforce-coverage-floors --strict` and `just check`. Verify that both pass and that `git status --short` shows no leftover from the temporary edits.

## Workflow follow-up

- At archive, sync the deltas into the living specs, and check that "Success without numeric floors" is gone from `test-coverage`.
- The next change adds tests for the weakest modules, removes their exceptions and raises the floors.
