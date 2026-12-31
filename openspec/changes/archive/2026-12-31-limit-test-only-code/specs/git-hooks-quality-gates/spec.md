# Spec Delta

## ADDED Requirements

### Requirement: Library code that only tests reach is limited

The quality pipeline SHALL fail when a group of library definitions that only tests reach has more than 20 lines in total. Such a definition is used by the test program, directly or through other definitions, and never by the executable. A group is the set of such definitions that references between them connect; one without such references is a group of its own. No list SHALL exempt a definition by name.

#### Scenario: One long function

- **WHEN** a library function of 21 lines is called by a test and by nothing else, and a contributor runs `just check`
- **THEN** the test-only code step fails and names the function

#### Scenario: Path split into small functions

- **WHEN** ten library functions of 15 lines call each other in a chain, and only a test calls the first one
- **THEN** the step fails and reports one group of 150 lines

#### Scenario: Group at the limit

- **WHEN** a group of definitions that only tests reach has exactly 20 lines
- **THEN** the step passes

#### Scenario: Unrelated small helpers

- **WHEN** two library functions of 15 lines are used only by tests, and neither refers to the other or to a shared definition that only tests reach
- **THEN** the step passes

#### Scenario: Code that the program runs too

- **WHEN** a library function of 60 lines is used by a test and also by the executable
- **THEN** the step does not count it

### Requirement: Length covers the whole definition

The length of a definition SHALL be the number of source lines from its first equation to its last line. Further equations, local definitions, and the comments and blank lines inside it SHALL count. The type signature and the documentation above the definition SHALL NOT count.

#### Scenario: Function with several equations

- **WHEN** a function has a one-line first equation followed by a second equation of 25 lines, and only a test calls it
- **THEN** its length is 26 lines and the step fails

#### Scenario: Long documentation

- **WHEN** a function of 5 lines has 30 lines of documentation above it, and only a test calls it
- **THEN** its length is 5 lines

### Requirement: A test-only code failure says what to do

A failed check SHALL list every group over the limit with its total length, its definitions with file, line and length, and the test files that use it. It SHALL name the three ways out: test the real code and delete the group, delete the group together with its tests, or move it to the test tree. It SHALL point to the section of `CONTRIBUTING.md` that explains the limit.

#### Scenario: Two groups in one run

- **WHEN** two separate groups are over the limit
- **THEN** one run reports both, the longer one first

#### Scenario: Reader finds the tests

- **WHEN** a group over the limit is used by one test file
- **THEN** the failure names that test file next to the group

### Requirement: The test-only code check fails when it cannot measure

The check SHALL fail with an error that names the cause when weeder is missing or fails, when a line of weeder's report cannot be read, or when a reported definition cannot be found. It SHALL NOT skip a definition that it cannot measure.

#### Scenario: Missing tool

- **WHEN** weeder is absent from `.tools/bin` and the check runs
- **THEN** it fails and names the install-dev-tools script

#### Scenario: Weeder fails

- **WHEN** weeder stops with an error, such as analysis files from another compiler version
- **THEN** the check fails and shows weeder's own message

#### Scenario: Definition without a source position

- **WHEN** weeder reports a name at a position where the analysis files hold no definition
- **THEN** the check fails and names that position

### Requirement: The test-only code check reads the release build

The test-only code check SHALL read the same collected files as weeder, from the non-coverage release-flavor build. It SHALL use the library and executable files to decide what the program reaches. It SHALL use the test files only to name the tests in a failure. It SHALL use the roots in the repository's weeder configuration.

#### Scenario: Coverage build has no effect

- **WHEN** a coverage run completes after a release build, and no source changed
- **THEN** the test-only code check gives the same result as before the coverage run

#### Scenario: Tests do not keep code alive

- **WHEN** a library function is called by many tests and never by the executable
- **THEN** the check counts it, although the weeder step reports nothing

## MODIFIED Requirements

### Requirement: Blocking quality pipeline

The configured git pre-commit hook and the project quality check entrypoint SHALL run the following steps in order, and SHALL fail the overall run if any step fails:

1. ormolu (format verification)
2. non-coverage release-flavor build that emits HIE for static analysis
3. coverage-enabled tests, coverage reports, and coverage checks on the debug coverage flavor (via the documented coverage entrypoint), which is the blocking test gate
4. hlint
5. stan
6. weeder
7. test-only code check (library code that only tests reach)

All seven steps are blocking. The pipeline SHALL NOT rely on a separate uninstrumented `cabal test all` as the sole test gate when the coverage entrypoint is configured. Stan, weeder and the test-only code check SHALL use HIE from the non-coverage release-flavor build, not HIE emitted by a coverage build. The optimized coverage flavor SHALL NOT be a step of this pipeline.

#### Scenario: Successful clean tree

- **WHEN** `.tools/bin` contains all required tools, the tree is ormolu-clean, the non-coverage release build succeeds, debug-coverage tests pass, required coverage reports are produced, every coverage check passes, and hlint, stan, weeder, and the test-only code check report no failures
- **THEN** the quality check entrypoint exits successfully

#### Scenario: Test failure blocks the pipeline

- **WHEN** debug-coverage tests fail
- **THEN** the overall hook or check fails and subsequent analyzer steps are not required to report success

#### Scenario: Coverage report failure blocks the pipeline

- **WHEN** debug-coverage tests pass but the coverage entrypoint fails to produce required reports
- **THEN** the overall hook or check fails

#### Scenario: Failed coverage check blocks the pipeline

- **WHEN** debug-coverage tests pass and reports are produced, but coverage is below a committed floor or another coverage check fails
- **THEN** the overall hook or check fails

#### Scenario: Formatter issues are enforced

- **WHEN** staged or selected Haskell sources are not formatted according to ormolu
- **THEN** the overall hook or check fails

#### Scenario: Analyzer failure blocks the pipeline

- **WHEN** hlint, stan, weeder, or the test-only code check exits with a failure status
- **THEN** the overall hook or check fails

#### Scenario: HIE build remains non-coverage

- **WHEN** the quality pipeline runs stan, weeder, or the test-only code check after a successful pipeline build step
- **THEN** analysis uses HIE produced by the non-coverage release-flavor build, not HIE from the debug coverage build or the optimized coverage flavor

### Requirement: Reused results are keyed on source and pin files

The format and lint steps SHALL treat every tracked Haskell source and the tool pin files as inputs. The lint step SHALL also treat its configuration file as an input. The build, coverage, stan, weeder, and test-only code steps SHALL treat as inputs every tracked file under `app/`, `src/`, `test/`, `data/`, `scripts/`, and `.config/`, plus the package `.cabal` file and `cabal.project`. Files outside those paths SHALL NOT invalidate a reused result.

#### Scenario: Tool pin bump reruns format and lint

- **WHEN** a tool version pin in `scripts/install-dev-tools` or `cabal.project` changes after a passing `hk check`
- **THEN** the next hook or check reruns ormolu and hlint

#### Scenario: Lint configuration change reruns lint

- **WHEN** the lint configuration file changes after a passing `hk check`
- **THEN** the next hook or check reruns hlint

#### Scenario: Test fixture change reruns the test gate

- **WHEN** a file under `test/fixtures/` or `data/` changes after a passing `hk check`
- **THEN** the next hook or check reruns the build and coverage steps

#### Scenario: Planning and documentation edits do not invalidate results

- **WHEN** only files under `openspec/` or top-level Markdown files change after a passing `hk check`
- **THEN** the next hook or check reuses the build, coverage, stan, weeder, and test-only code results

### Requirement: A clean tree is checked too

The quality check entrypoint SHALL run or reuse the build, coverage, stan, weeder and test-only code steps even when no file differs from the last commit. Format verification and hlint check changed files, so on a clean tree they MAY have nothing to check.

#### Scenario: Clean tree without a recorded pass

- **WHEN** a contributor runs `just check` on a clean tree and the build, coverage, stan, weeder and test-only code steps have no recorded pass for its content
- **THEN** all five steps run
- **AND** the check fails when one of them fails

#### Scenario: Clean tree with recorded passes

- **WHEN** a contributor commits right after a green `just check` and runs `just check` again
- **THEN** the build, coverage, stan, weeder and test-only code steps are reported as previously passed and do not rerun
