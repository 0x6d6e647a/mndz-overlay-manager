# Spec Delta

## MODIFIED Requirements

### Requirement: Product module scope and excludes

Scored coverage SHALL include product modules under the library (`src/`) and, when instrumented and present in the coverage map, executable modules under `app/`. Modules that exist solely as test scaffolding or injectability seams under the library (including apply test-support modules) SHALL be excluded from the scored product denominator. Modules that the build tool generates SHALL be excluded too. The coverage floor file SHALL name every excluded module with a reason.

#### Scenario: TestSupport not in product denominator

- **WHEN** overall product coverage percentages are computed
- **THEN** apply test-support scaffolding modules (including `Update.Apply.TestSupport` when present) are not counted in the denominator of those product percentages

#### Scenario: Library product modules are in scope

- **WHEN** overall product coverage percentages are computed
- **THEN** non-excluded library modules under `src/` that appear in the HPC map are included in the scored set

#### Scenario: Generated modules are not in the product denominator

- **WHEN** overall product coverage percentages are computed
- **THEN** the module that the build tool generates for package data paths is not counted in the denominator

### Requirement: Human and machine report artifacts

The coverage entrypoint SHALL produce:

1. **Human-oriented** HPC markup (HTML or equivalent) for inspecting uncovered expressions.
2. **Machine-readable** summary with the metrics, the floors, and whether the run checked them, and a concise table in gate logs.

Generated coverage outputs SHALL be written under a repository-documented location that is gitignored. The project SHALL NOT require committing HTML markup or `.tix` files for this capability.

#### Scenario: HTML markup is generated

- **WHEN** the coverage entrypoint completes successfully
- **THEN** markup output exists under the documented coverage output directory

#### Scenario: Machine summary is generated

- **WHEN** the coverage entrypoint completes successfully
- **THEN** a machine-readable summary file exists under the documented coverage output directory and includes Overall, Unit, and Integration metrics and the Overall floors

#### Scenario: Generated coverage is not versioned

- **WHEN** coverage artifacts are written to the documented output directory
- **THEN** that directory (or those artifact patterns) is ignored by git

### Requirement: A hung test fails the run with its name

The test suite SHALL bound every test with a per-test timeout of 60 seconds by default, in every flavor and however the suite is started, including the coverage entrypoint. A test that exceeds its timeout SHALL fail, SHALL be named in the output, and SHALL make the run exit with a non-zero status. Every coverage run SHALL be bounded alike.

#### Scenario: A test that never finishes

- **WHEN** a test blocks forever during the coverage run
- **THEN** the run reports that test as timed out by name, the other tests still run, and the coverage entrypoint exits with a non-zero status instead of waiting indefinitely

#### Scenario: A healthy suite is unaffected

- **WHEN** every test completes within the timeout
- **THEN** the timeout produces no failure and the coverage entrypoint outcome depends only on test results, report production, and the coverage checks

## REMOVED Requirements

### Requirement: Success without numeric floors

**Reason**: The coverage gate enforces floors, so tests that pass and reports that exist are no longer enough.

**Migration**: "Coverage gate success conditions" replaces it and keeps the scenario "Missing reports fail the entrypoint". The floors themselves are in "Overall coverage floors" and "Per-module coverage floor".

## ADDED Requirements

### Requirement: Coverage gate success conditions

Successful completion of the gate coverage entrypoint SHALL mean: coverage-enabled tests exit successfully, the required human and machine reports are produced, and every coverage check passes. The coverage checks are the Overall floors and their distance limit, the per-module floor and its exceptions, the scoring of every library module, and the validity of the coverage floor file.

#### Scenario: Passing tests are not enough

- **WHEN** every test passes and the reports are produced, but one coverage check fails
- **THEN** the coverage entrypoint exits with a non-zero status

#### Scenario: Missing reports fail the entrypoint

- **WHEN** coverage-enabled tests pass but required report artifacts cannot be produced
- **THEN** the coverage entrypoint exits with a non-zero status

### Requirement: Coverage runs every test once

The coverage entrypoint SHALL run the suite in two parts: the Unit group, and every test outside it. Together they SHALL run every test exactly once. Overall coverage SHALL be the union of both parts. The Integration row SHALL report the second part.

#### Scenario: A test outside both groups still runs

- **WHEN** a test belongs to neither the Unit group nor the Integration group
- **THEN** the coverage entrypoint runs it, fails if it fails, and counts its coverage in the Integration and Overall rows

#### Scenario: Code reached from both parts

- **WHEN** a Unit test and an Integration test reach the same expression
- **THEN** the expression counts once in the Overall row

### Requirement: Coverage percentages are rounded down

The coverage table, the summary, and coverage failures SHALL round percentages down, so that a value below a floor is never shown as equal to it. Checks SHALL compare exact counts, not rounded percentages.

#### Scenario: A value just below a floor

- **WHEN** Overall expressions are at 82.998% and the floor is 83.0%
- **THEN** the check fails, and the table and the failure show 82.99%, not 83.00%

### Requirement: Overall coverage floors

The gate coverage entrypoint SHALL fail when Overall coverage of expressions or of alternatives is below its committed floor. A value exactly at its floor SHALL pass. The Unit row, the Integration row, and booleans SHALL have no floor.

#### Scenario: Coverage below a floor

- **WHEN** all tests pass and Overall coverage of alternatives is below its floor
- **THEN** the coverage entrypoint exits with a non-zero status

#### Scenario: Coverage exactly at a floor

- **WHEN** the floor is 83.0% and exactly 83.0% of expressions are covered
- **THEN** the floor check passes

#### Scenario: Moving a test between groups

- **WHEN** a test moves from the Unit group to the Integration group and nothing else changes
- **THEN** the Unit and Integration rows can change, and no floor check fails because of it

### Requirement: Floors stay close to actual coverage

The gate coverage entrypoint SHALL fail when Overall coverage of a metric with a floor is more than 1.0 percentage point above that floor. The failure SHALL print a new value for every floor that can be raised, in the form the floor file uses. A suggested value SHALL be at least 0.1 percentage points below the measured value. The entrypoint SHALL NOT change the floor file.

#### Scenario: Coverage outgrew its floor

- **WHEN** the alternatives floor is 71.0% and Overall coverage of alternatives is 72.04%
- **THEN** the coverage entrypoint exits with a non-zero status and suggests `alternatives: 71.5`

#### Scenario: Coverage exactly at the limit

- **WHEN** a floor is 83.0% and exactly 84.0% of expressions are covered
- **THEN** the distance check passes

### Requirement: Per-module coverage floor

The gate coverage entrypoint SHALL fail when a scored module has a smaller share of its expressions covered than the committed per-module floor, unless the coverage floor file lists that module as an exception with a reason. The floor SHALL apply to modules of every size. A module without expressions SHALL pass.

#### Scenario: A new module without tests

- **WHEN** a change adds a library module whose expressions no test reaches, and Overall coverage stays above its floors
- **THEN** the coverage entrypoint exits with a non-zero status and names the module

#### Scenario: A listed exception below the floor

- **WHEN** a module is below the per-module floor and the coverage floor file lists it as an exception
- **THEN** that module does not fail the check

### Requirement: Exceptions are removed when no longer needed

The gate coverage entrypoint SHALL fail when a module listed as an exception is at least 5 percentage points above the per-module floor. The failure SHALL say to remove the exception.

#### Scenario: An exception that is no longer needed

- **WHEN** the per-module floor is 60% and a listed exception has 65% of its expressions covered
- **THEN** the coverage entrypoint exits with a non-zero status and says to remove that exception

#### Scenario: An exception just above the floor

- **WHEN** the per-module floor is 60% and a listed exception has 62% of its expressions covered
- **THEN** the exception passes, and removing it also passes

### Requirement: Every library module is scored or listed

The gate coverage entrypoint SHALL fail when a library module of the package has no coverage data and the coverage floor file does not list it as unscored with a reason. It SHALL also fail when a module listed as unscored does have coverage data.

#### Scenario: A module the test suite never links

- **WHEN** a library module is used only by the executable, so the test suite does not link it
- **THEN** the coverage entrypoint exits with a non-zero status and names the module as unscored

#### Scenario: A listed module becomes scored

- **WHEN** a module is listed as unscored and coverage data for it exists
- **THEN** the coverage entrypoint exits with a non-zero status and says to remove the entry

### Requirement: Committed coverage floor file

The repository SHALL hold one committed coverage floor file with the Overall floors, the per-module floor, the exceptions, the excluded modules, and the unscored modules. The coverage entrypoint SHALL reject a missing file, an unreadable value, an unknown, repeated, or missing entry, an entry without a reason, and a module name the package does not have. A problem that does not depend on coverage data SHALL be reported before any test runs, with its line when it has one.

#### Scenario: A misspelled entry

- **WHEN** the floor file has a line the entrypoint does not recognize
- **THEN** the entrypoint exits with a non-zero status before any test runs and names the file and the line

#### Scenario: The floor file is missing

- **WHEN** the floor file does not exist
- **THEN** the entrypoint exits with a non-zero status, names the expected path, and does not treat the floors as zero

#### Scenario: An exception for a deleted module

- **WHEN** the floor file lists an exception for a module the package no longer has
- **THEN** the entrypoint exits with a non-zero status and names that entry

### Requirement: Coverage failures explain themselves

A failed floor check SHALL name the metric or module, its measured value, the floor, how many more covered expressions or alternatives are needed, and the path of the HTML report. One run SHALL report every failed coverage check on standard error. The reports of that run SHALL exist when the entrypoint exits.

#### Scenario: Two failures in one run

- **WHEN** Overall expressions are below their floor and one module is below the per-module floor
- **THEN** one run reports both, each with its measured value, its floor, and the shortfall

#### Scenario: Reports survive a floor failure

- **WHEN** coverage is below a floor
- **THEN** the HTML markup and the summary of that run exist when the coverage entrypoint exits

### Requirement: Coverage failures show what changed

When a coverage check fails, the coverage entrypoint SHALL list the modules whose coverage changed most since the last run in which every check passed in that checkout, with the largest negative effect on Overall first. It SHALL say so when no earlier passing run is recorded. The record SHALL NOT be committed.

#### Scenario: A change lowers coverage

- **WHEN** the gate passed earlier in the same checkout and a change then drops Overall below a floor
- **THEN** the failure lists the modules responsible, with their coverage before and after

#### Scenario: First run in a new checkout

- **WHEN** a coverage check fails and no passing run is recorded
- **THEN** the failure still reports every failed check and says that there is no earlier pass to compare with

### Requirement: Optimized coverage only reports

The documented optimized coverage command SHALL produce the same reports without running the coverage checks, except that an invalid coverage floor file SHALL still fail it. It SHALL say that the floors apply to the debug coverage flavor.

#### Scenario: Optimized coverage below a floor

- **WHEN** a contributor runs the documented optimized coverage command and coverage is below a floor
- **THEN** the reports are produced, the output says that floors apply to the debug coverage flavor, and the command exits successfully

### Requirement: Coverage needs only the GHC toolchain

The coverage commands SHALL need no language runtime or coverage tool beyond what ships with GHC and Cabal.

#### Scenario: A host without Python

- **WHEN** a contributor runs the documented coverage entrypoint on a host with GHC and Cabal but without Python
- **THEN** the tests, the reports, and the coverage checks all run
