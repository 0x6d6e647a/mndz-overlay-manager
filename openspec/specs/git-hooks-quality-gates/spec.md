# git-hooks-quality-gates Specification

## Purpose

Define project quality gates enforced via hk git hooks and check entrypoints: Cabal-managed local tools, strict bootstrap, blocking format / non-coverage release-flavor build / debug-coverage test+report / lint / analysis pipeline, and release-flavor HIE for stan and weeder.

## Requirements

### Requirement: Project-local quality tools are Cabal-managed

The project SHALL pin and install the quality tools ormolu, hlint, stan, and weeder via Cabal into a project-local `.tools/bin` directory. Tool versions SHALL be constrained in project Cabal configuration. The ambient system PATH SHALL NOT be relied upon as the source of these tool binaries for hooks.

#### Scenario: Install script populates tool binaries

- **WHEN** a developer runs the documented install-dev-tools script from the repository root with a working Cabal and project GHC
- **THEN** executable binaries for ormolu, hlint, stan, and weeder are present under `.tools/bin`

#### Scenario: Tool versions are pinned in the repository

- **WHEN** a reader inspects the project Cabal configuration committed in the repository
- **THEN** version constraints for ormolu, hlint, stan, and weeder are present so installs are reproducible

### Requirement: Strict missing-tool policy

Hooks and quality check entrypoints SHALL fail if any required tool binary is missing or not executable under `.tools/bin`. They SHALL NOT auto-install tools. Failure output SHALL instruct the user to run the install-dev-tools script.

#### Scenario: Missing tool blocks the check

- **WHEN** a required tool binary is absent from `.tools/bin` and the developer runs the quality check entrypoint or a git hook that needs that tool
- **THEN** the run fails with a non-zero exit status and a message that names the install-dev-tools script

#### Scenario: No silent fallback to global tools

- **WHEN** a tool exists only on the system PATH but not under `.tools/bin`
- **THEN** the quality check entrypoint or hook still fails the strict missing-tool check for that tool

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

### Requirement: Coverage entrypoint is part of hk configuration

The repository `hk.pkl` (or equivalent hk configuration) SHALL invoke the documented coverage entrypoint as the blocking test-and-coverage step of the quality pipeline for pre-commit and for `hk check` (or the project’s documented check entrypoint).

#### Scenario: Pre-commit runs coverage

- **WHEN** hk pre-commit hooks are active and a developer creates a commit
- **THEN** hk runs the coverage-enabled test and report step as part of the configured pipeline

#### Scenario: Manual check runs coverage

- **WHEN** a developer runs `hk check` with tools installed
- **THEN** the same coverage-enabled test and report step is required for success

### Requirement: HIE artifacts for static analysis

Project build configuration SHALL enable generation of HIE files (including `-fwrite-ide-info`) for the dev flavor and the release flavor. The quality pipeline SHALL collect those files into a stable per-flavor HIE directory, with separate library, executable, and test outputs so the executable and test entry modules do not overwrite each other. Stan and weeder SHALL read only the release flavor's collected HIE directory. Coverage builds SHALL NOT write or replace that directory. Generated HIE output and flavor build directories SHALL be gitignored.

#### Scenario: Build emits HIE for analysis

- **WHEN** the non-coverage release-flavor build used by the quality pipeline completes
- **THEN** HIE files for compiled library, executable, and test modules exist under the release flavor's collected HIE directory

#### Scenario: Coverage does not replace release HIE

- **WHEN** the debug coverage gate build completes after a release-flavor HIE collection
- **THEN** the release flavor's collected HIE files are unchanged

#### Scenario: HIE directory is not versioned

- **WHEN** HIE files are generated under a flavor's collected HIE directory
- **THEN** that directory is ignored by git

### Requirement: Weeder configuration

The repository SHALL include a weeder configuration that defines roots appropriate to this package (including executable and test entrypoints as needed) so dead-code analysis is meaningful for a library-plus-executable layout. Weeder configuration SHALL NOT list every library module as a blanket `root-modules` entry solely to suppress weeds on an application-internal library surface. Roots SHALL reflect real program entrypoints and any intentionally public exports that are justified in the configuration comments or project docs.

#### Scenario: Weeder runs with project config

- **WHEN** weeder is invoked as part of the quality pipeline with HIE files present
- **THEN** weeder uses the repository weeder configuration file and exits non-zero only when it reports weeds (or a tool error), not because configuration is missing

#### Scenario: Roots are not a full-module blanket

- **WHEN** a reader inspects the committed weeder configuration
- **THEN** `root-modules` does not enumerate essentially the entire library module set without entrypoint-oriented justification

### Requirement: hk-based hook entrypoints

The repository SHALL provide an `hk.pkl` configuration that wires the quality pipeline for at least pre-commit and for hk's check/fix entrypoints. Developers with hk installed SHALL be able to install hooks via `hk install` (or use an existing global hk install that picks up this `hk.pkl`).

#### Scenario: Pre-commit uses project hk config

- **WHEN** hk hooks are active for the repository and the developer creates a commit
- **THEN** hk runs the configured pre-commit steps from the repository `hk.pkl`

#### Scenario: Manual check uses the same gates

- **WHEN** a developer runs `hk check` (or the project's documented check alias) with tools installed
- **THEN** the same blocking quality pipeline requirements apply

### Requirement: Stan configuration is repository-owned

The repository SHALL include a Stan configuration file used by the quality pipeline. The configuration MAY exclude some severities or categories with documented project intent, but the quality pipeline SHALL still invoke stan as a blocking step. Tightening excludes (enabling previously deferred severities) SHALL keep `hk check` / stan green for the committed baseline.

#### Scenario: Stan config present for pipeline

- **WHEN** a developer inspects the repository for static analysis configuration
- **THEN** a Stan configuration file exists and is what the quality pipeline uses for stan

#### Scenario: Enabled checks are passable

- **WHEN** the tree is clean relative to the committed Stan baseline and HIE is fresh
- **THEN** stan exits successfully under the quality pipeline

### Requirement: Project Cabal builds use host-CPU parallelism

The repository Cabal project configuration SHALL set package-level job concurrency to the host processor count (Cabal `$ncpus` or equivalent) and SHALL enable Cabal’s GHC jobserver semaphore so components can compile modules in parallel without oversubscribing the host. Project-aware quality-gate builds (`cabal build all` or equivalent non-coverage HIE build, and coverage-enabled `cabal test` via the coverage entrypoint) SHALL inherit these settings without requiring per-invocation flags in hk configuration.

#### Scenario: Project file enables jobs and semaphore

- **WHEN** a reader inspects the committed Cabal project configuration
- **THEN** it configures jobs equal to host CPU count (via `$ncpus` or equivalent) and enables the semaphore option

#### Scenario: Bare quality-gate build inherits parallelism

- **WHEN** the quality pipeline runs a non-coverage `cabal build all` (or equivalent) with the project configuration
- **THEN** that build uses the project jobs and semaphore settings without hk needing to pass `-j` or `--semaphore` on the command line

### Requirement: install-dev-tools enables parallelism when ignoring the project

The install-dev-tools script SHALL pass package-level parallel jobs and GHC jobserver semaphore flags (for example `-j --semaphore`) to its `cabal install` invocation when that invocation uses `--ignore-project` (or otherwise does not load the repository project file). Those flags SHALL allow the tool install to use host-CPU parallelism equivalent in intent to the project Cabal configuration.

#### Scenario: Tool install passes parallel flags

- **WHEN** a developer runs the documented install-dev-tools script
- **THEN** the `cabal install` command includes flags that enable multi-job builds and the Cabal semaphore (or an equivalent combination that achieves host-CPU parallel package and module compilation)

### Requirement: Test gate ignores the invoking repository environment

The blocking test gate SHALL ignore inherited Git repository-location variables. A git command it runs against a named directory SHALL apply to that directory. The gate SHALL NOT set `core.worktree` on the repository that launched the suite.

#### Scenario: Linked worktree environment does not retarget the common config

- **WHEN** the suite is launched with Git's repository-location variables pointing at a linked worktree, and a test initializes a repository in a temporary directory
- **THEN** that temporary directory is a git work tree
- **AND** the worktree's common config has no `core.worktree` value written by the suite

#### Scenario: Unset environment still creates a temporary work tree

- **WHEN** those variables are unset and a test initializes a repository in a temporary directory
- **THEN** that temporary directory is a git work tree

### Requirement: HK version and offline schema loading

The project quality gate SHALL support system-managed HK 2.15.0 or newer. The hook configuration SHALL load its schema without requiring a network download. `CONTRIBUTING.md` SHALL document the minimum supported HK version.

#### Scenario: Configuration loads on a fresh installation

- **WHEN** a contributor runs `hk validate` with HK 2.15.0, an empty HK cache, and no network access
- **THEN** HK loads and validates the repository hook configuration

### Requirement: Overlay HK provides offline Pkl modules

Every supported build of `dev-util/hk` from the mndz overlay SHALL resolve `hk:/Config.pkl` and `hk:/Builtins.pkl` offline with empty HK and Pkl caches.

#### Scenario: Overlay package validates both bundled module entry points

- **WHEN** a contributor runs the overlay-packaged `hk validate` on a configuration that amends `hk:/Config.pkl` and imports and uses a builtin from `hk:/Builtins.pkl`, with empty caches and no network access
- **THEN** validation succeeds

### Requirement: Formatting entrypoints do not stage files

The project’s `hk fix` entrypoint SHALL format selected Haskell sources in place and SHALL NOT add them to the git index. `hk check` SHALL NOT format in place and SHALL NOT stage files as part of the format step.

#### Scenario: hk fix leaves the index unchanged

- **WHEN** a contributor or agent runs `hk fix` and ormolu rewrites one or more tracked Haskell files
- **THEN** those files are updated on disk
- **AND** they are not staged solely because `hk fix` ran

#### Scenario: hk check does not stage

- **WHEN** a contributor runs `hk check` and sources are already ormolu-clean
- **THEN** the format step does not modify files
- **AND** the git index is not changed by that step

### Requirement: Pre-commit is check-oriented

The pre-commit hook SHALL only check. It SHALL NOT format, rewrite, or restage files. It SHALL stash unstaged hunks before its checks run, so it checks exactly the content being committed, and SHALL restore them afterwards without staging them.

#### Scenario: Pre-commit does not format staged sources

- **WHEN** a contributor stages a Haskell file that is not ormolu-clean and creates a commit
- **THEN** the pre-commit hook fails without rewriting that file
- **AND** the commit is not created

#### Scenario: Pre-commit checks only staged content

- **WHEN** a contributor has staged Haskell files, has unstaged hunks in the worktree, and creates a commit
- **THEN** pre-commit checks the staged content without the unstaged hunks
- **AND** after the hook finishes, the unstaged hunks are still in the worktree and not staged

### Requirement: Quality steps reuse passing results

Each quality pipeline step except the tool preflight SHALL be reported as passed, without rerunning, when it already passed in a cache-enabled `hk check` or pre-commit on byte-identical content of every input it depends on. A reused pass counts as the step running and passing. A step that failed, or whose inputs changed since it last passed, SHALL run. The tool preflight SHALL run on every hook and check.

#### Scenario: Commit after a green check reuses results

- **WHEN** `hk check` passes and the contributor then commits exactly the changes that check saw, with no further edits to step inputs
- **THEN** pre-commit reports each step except the preflight as previously passed and does not rerun it
- **AND** the commit is created

#### Scenario: Changed source reruns affected steps

- **WHEN** a Haskell source under `src/` changes after a passing `hk check`
- **THEN** the next hook or check reruns every step whose inputs include that file

#### Scenario: Failed step is not reused

- **WHEN** a step failed on its previous run and its inputs are unchanged
- **THEN** the next hook or check runs that step again

#### Scenario: Preflight always runs

- **WHEN** every other step's inputs are unchanged since they passed
- **THEN** the tool preflight still runs and still fails if a required tool is missing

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

### Requirement: Uncached quality run on demand

Contributors SHALL be able to force every quality step to run regardless of earlier passes: `hk cache clear` before a check forces a run that records its passes, and `HK_CACHE=0` forces a run that records none. `CONTRIBUTING.md` SHALL document both and SHALL name a compiler upgrade as a case that needs a forced run.

#### Scenario: Clearing the cache forces a full run that is then reused

- **WHEN** a contributor runs `hk cache clear && just check` after a passing `just check` with no input changes
- **THEN** every step runs again
- **AND** a following commit with no further input changes reports each step except the preflight as previously passed

#### Scenario: HK_CACHE=0 runs everything and records nothing

- **WHEN** a contributor runs `HK_CACHE=0 just check` after a passing `just check` with no input changes
- **THEN** every step runs again
- **AND** that run records no passes for later reuse

#### Scenario: Forced runs are documented

- **WHEN** a reader looks up the quality pipeline in `CONTRIBUTING.md`
- **THEN** it describes `hk cache clear && just check` as the way to force a full run, notes that `HK_CACHE=0` records no passes, and names a GHC upgrade as a reason to force a run

### Requirement: Release builds fail on compiler warnings

Every build of the release flavor SHALL fail when the compiler reports a warning in the library, the executable, the test suite, or the C code generated for their bindings to C. No warning class SHALL be exempt, including deprecations. The quality pipeline's build step is a release-flavor build, so a warning SHALL fail `hk check` and the pre-commit hook.

#### Scenario: Warning in a test module blocks the gate

- **WHEN** a test module contains an unused import and a contributor runs `just check`
- **THEN** the build step fails and names the file and the import

#### Scenario: Warning in generated C blocks the gate

- **WHEN** a module binds a C function that its header marks as deprecated and a contributor runs `just check`
- **THEN** the build step fails and names the function

#### Scenario: Warning in a struct binding blocks the gate

- **WHEN** the C compiler reports a warning while a `.hsc` module is processed and a contributor runs `just check`
- **THEN** the build step fails and names the module's file

#### Scenario: Deprecated function blocks the gate

- **WHEN** a dependency update deprecates a function the manager calls, and the calling module is compiled in the release flavor
- **THEN** the build fails and names the deprecated function

#### Scenario: Rerun without a fix fails again

- **WHEN** a release-flavor build failed on a warning and the contributor builds that flavor again without editing anything
- **THEN** the build fails again on the same warning

### Requirement: Development builds report warnings without failing

Builds of the dev and debug coverage flavors SHALL print compiler warnings and SHALL NOT fail because of them.

#### Scenario: Unfinished edit still runs its tests

- **WHEN** a contributor leaves an unused import in a module and runs `just test`
- **THEN** the build prints the warning
- **AND** the tests run

### Requirement: One warning set for every component

The library, the executable, and the test suite SHALL be compiled with the same set of enabled warnings. The set SHALL cover the compiler's standard warnings, upcoming language changes, redundant constraints, declared dependencies that nothing uses, and record field reads that can fail for some constructors. No component SHALL turn off a warning that another component enables.

#### Scenario: Unused dependency is reported

- **WHEN** a component declares a dependency that none of its modules use
- **THEN** a release-flavor build fails and names the dependency

#### Scenario: Unsafe field read is reported

- **WHEN** code reads a record field from a value whose constructor may not have that field
- **THEN** a release-flavor build fails and names the field and the constructors that lack it

#### Scenario: Tests have no exemption

- **WHEN** a reader compares the warning options of the test suite with those of the library
- **THEN** the test suite turns off none of them

### Requirement: Lint rejects per-file compiler options

The lint step SHALL fail when a tracked Haskell source sets compiler options for itself, so that a warning cannot be silenced inside a file. The lint step SHALL keep its default hints.

#### Scenario: Silencing pragma fails lint

- **WHEN** a module starts with a pragma that turns off a compiler warning and a contributor runs `just hlint`
- **THEN** the lint step fails and names the file and the pragma

#### Scenario: Default hints still apply

- **WHEN** a module contains code that a default hint flags
- **THEN** the lint step still fails with that hint

### Requirement: Terminal progress check compiles its probe strictly

`scripts/test-progress-terminal` SHALL compile its probe program with the compiler's standard warnings enabled and SHALL stop before opening a terminal session if the compiler reports one.

#### Scenario: Warning in the probe stops the check

- **WHEN** the probe program contains an unused import and a contributor runs the terminal progress check
- **THEN** the check fails with the compiler's message and starts no terminal session

### Requirement: A clean tree is checked too

The quality check entrypoint SHALL run or reuse the build, coverage, stan, weeder and test-only code steps even when no file differs from the last commit. Format verification and hlint check changed files, so on a clean tree they MAY have nothing to check.

#### Scenario: Clean tree without a recorded pass

- **WHEN** a contributor runs `just check` on a clean tree and the build, coverage, stan, weeder and test-only code steps have no recorded pass for its content
- **THEN** all five steps run
- **AND** the check fails when one of them fails

#### Scenario: Clean tree with recorded passes

- **WHEN** a contributor commits right after a green `just check` and runs `just check` again
- **THEN** the build, coverage, stan, weeder and test-only code steps are reported as previously passed and do not rerun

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
