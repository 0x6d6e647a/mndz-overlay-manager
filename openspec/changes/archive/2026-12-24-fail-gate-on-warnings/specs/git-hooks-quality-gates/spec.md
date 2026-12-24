# Spec Delta

## ADDED Requirements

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

## MODIFIED Requirements

### Requirement: Reused results are keyed on source and pin files

The format and lint steps SHALL treat every tracked Haskell source and the tool pin files as inputs. The lint step SHALL also treat its configuration file as an input. The build, coverage, stan, and weeder steps SHALL treat as inputs every tracked file under `app/`, `src/`, `test/`, `data/`, `scripts/`, and `.config/`, plus the package `.cabal` file and `cabal.project`. Files outside those paths SHALL NOT invalidate a reused result.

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
- **THEN** the next hook or check reuses the build, coverage, stan, and weeder results
