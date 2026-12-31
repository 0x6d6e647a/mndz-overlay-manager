# test-coverage Specification

## Purpose

Haskell Program Coverage (HPC) instrumentation and reporting for the tasty suite: Overall / Unit / Integration breakdowns, product-module scope with scaffolding excludes, human and machine report artifacts, a debug coverage flavor as the gate with a separate optimized coverage command, and committed coverage floors that the gate enforces.

## Requirements

### Requirement: HPC is the coverage engine

The project SHALL measure test coverage of product Haskell code using GHC Haskell Program Coverage (HPC) via Cabal’s coverage-enabled test builds (`--enable-coverage` or equivalent). Coverage metrics SHALL be those HPC reports natively, including at least **expressions**, **alternatives**, and **booleans**. The project SHALL NOT require assembly-level, MC/DC, or non-HPC coverage tools for this capability.

#### Scenario: Coverage run uses Cabal HPC

- **WHEN** a developer or quality gate runs the documented coverage entrypoint from the repository root
- **THEN** tests are executed with coverage enabled and HPC artifacts (such as `.tix` and mix data) are produced for reporting

#### Scenario: Primary metrics are HPC-native

- **WHEN** a coverage summary report is generated
- **THEN** the summary includes percentages (or equivalent counts) for expressions, alternatives, and booleans for the scored product modules

### Requirement: Coverage broken down by test isolation level

Coverage reporting SHALL provide breakdowns for:

1. **Overall** — coverage from the full test suite (or the union of isolation-level runs).
2. **Unit** — coverage attributed to unit-isolation tests.
3. **Integration** — coverage attributed to integration-isolation tests.

**Unit** tests SHALL mean single-concern library tests that do not exercise multi-step product pipelines (apply/plan/commit spine), with I/O limited to reading small committed fixtures or pure in-memory behavior. Property-based tests (e.g. QuickCheck/`testProperty`) SHALL be classified as Unit technique, not a separate coverage row.

**Integration** tests SHALL mean tests that orchestrate multiple product modules in a workflow, mutate temporary overlay trees, or drive apply/plan environments with injectable runners and multi-phase behavior.

#### Scenario: Summary has three isolation rows

- **WHEN** the coverage entrypoint completes successfully
- **THEN** the machine-readable summary includes distinct Overall, Unit, and Integration sections (or equivalent rows) each with the required HPC metrics

#### Scenario: Property tests count as Unit

- **WHEN** the Properties (or equivalent property-based) tests run under coverage attribution
- **THEN** their contribution is included in the Unit breakdown and not as a separate isolation level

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

### Requirement: Documented local coverage entrypoint

The repository SHALL provide a documented command, invoked from the repository root, that runs coverage-enabled tests on the debug coverage flavor and generates the required reports. That command SHALL be the blocking coverage step of the quality gate. The debug coverage flavor SHALL be compiled without optimization and SHALL include debug info and runtime stack provenance so a failing gate process can be rerun under a debugger or with the runtime's stack dump.

The repository SHALL also provide a documented optimized coverage command that instruments the release flavor. That command SHALL NOT be the blocking coverage step of the quality gate, and it SHALL NOT replace the debug coverage flavor's build products.

Both commands SHALL be suitable for manual use. Neither SHALL require non-GHC coverage tools under `.tools/bin`.

#### Scenario: Contributor can run coverage locally

- **WHEN** a contributor follows CONTRIBUTING instructions for coverage
- **THEN** they can invoke a single documented entrypoint that builds the debug coverage flavor and produces the Overall/Unit/Integration reports

#### Scenario: Gate coverage binary is the debug flavor

- **WHEN** the documented gate coverage entrypoint builds the test suite
- **THEN** the suite runs from the unoptimized debug coverage flavor, not from the optimized coverage flavor

#### Scenario: Optimized coverage is separate

- **WHEN** a contributor runs the documented optimized coverage command
- **THEN** the release flavor is instrumented, the debug coverage flavor's build products remain, and the quality gate does not treat that command as its coverage step

### Requirement: Failing gate coverage can be diagnosed

Contributor and agent documentation SHALL state that a failure of the gate coverage entrypoint is a debug-coverage binary, and SHALL state how to rerun a single test pattern on that same flavor and how to request a runtime stack dump from that binary.

#### Scenario: Docs name the debug rerun

- **WHEN** a contributor or agent reads the documented recovery for a failing coverage gate
- **THEN** the documentation names the debug coverage flavor, the single-pattern rerun, and the runtime stack dump

### Requirement: A hung test fails the run with its name

The test suite SHALL bound every test with a per-test timeout of 60 seconds by default, in every flavor and however the suite is started, including the coverage entrypoint. A test that exceeds its timeout SHALL fail, SHALL be named in the output, and SHALL make the run exit with a non-zero status. Every coverage run SHALL be bounded alike.

#### Scenario: A test that never finishes

- **WHEN** a test blocks forever during the coverage run
- **THEN** the run reports that test as timed out by name, the other tests still run, and the coverage entrypoint exits with a non-zero status instead of waiting indefinitely

#### Scenario: A healthy suite is unaffected

- **WHEN** every test completes within the timeout
- **THEN** the timeout produces no failure and the coverage entrypoint outcome depends only on test results, report production, and the coverage checks

### Requirement: The per-test timeout can be overridden

The per-test timeout SHALL be overridable for a single run without editing the repository, by the suite's timeout command-line option or its environment variable. An explicit value SHALL take precedence over the default.

#### Scenario: A shorter timeout from the command line

- **WHEN** a contributor runs the suite with a timeout shorter than a test's duration
- **THEN** that test fails as timed out and is named, regardless of the default

#### Scenario: A longer timeout from the environment

- **WHEN** a contributor sets the timeout environment variable to a value longer than the default and runs a test that exceeds the default but not that value
- **THEN** the test passes

### Requirement: Contributor documentation names the test timeout

Contributor documentation SHALL state the default per-test timeout, SHALL state how to override it for one run, and SHALL state that a timed-out test is rerun like any other failing gate test, with a single-pattern rerun on the debug coverage flavor.

#### Scenario: Docs describe the timeout

- **WHEN** a contributor or agent reads the documented recovery for a failing coverage gate
- **THEN** the documentation names the default timeout, how to override it, and that a timeout failure names the test to rerun

### Requirement: Suite exercises required product surfaces

The test suite SHALL exercise product code (not local reimplementations) under Unit and/or Integration isolation as defined by this capability, using fakes or injectable runners so the coverage gate does not require live network, interactive pinentry, or host package-manager binaries for success. Coverage SHALL include at least:

1. **Pure and CLI** — option resolution, work-command parse edges (including `github-token` and `--force`), preflight pure helpers, version-tag and SSH-identity pure helpers, config load error messaging and path selection, overlay validation failures, GitHub token resolution edges (envelope vs plaintext vs env, env warnings, decrypt when live `api.github.com` work is required, skip-decrypt when this run will not call GitHub), `github.com` origin owner/repo parse, `mndz1.` envelope detect/round-trip with a test wrapping password and the encryption settings that the program writes, refusal of a damaged envelope before the password prompt, GitHub HTTP error formatting (status, JSON message, rate-limit headers), rate-limit/401 classification, and technique/ecosystem/package-key pure helpers; logging bootstrap construction for controlled verbosity and color.
2. **Ecosystem builders** — pure helpers and builder entry points for npm, bun, cargo, Sbcl, Uv, and Pdm (and Go vendor as product exposes them) with at least one successful path over fakes and one controlled failure path per ecosystem; equal treatment across those ecosystems. For Uv and Pdm: the exact command lines and the files in the finished tarball on success, and the failure of each external step.
3. **Check and plan** — product Check and Deps.Plan pipelines for DepsAndAssets ecosystems Go, Npm, Bun, and Cargo, and Deps.Plan pipelines for Uv and Pdm at the repository root and in a lock subdirectory, with injectable fetchers/plan ops; at least one multi-package or multi-phase workflow under Integration; GitHub health skip on valid check-cache hits; command abort on fake rate-limit/401 including completed `outdated` stdout then exit `1`.
4. **Materialize and apply** — materialize/deps-and-assets apply paths for npm, bun, and cargo (and Go where residual gaps exist), including a reuse path when the product defines one; the full path for Uv and Pdm, including a plan that lacks the Python slot or the git tag; multi-package apply orchestration under Integration with jobs=1 and jobs greater than 1; content-fix check paths for Go, Npm, Bun, and Cargo on controlled temporary trees.
5. **Process adapters and HTTP** — production process adapters for ecosystem builders, for the Portage tools container (`ebuild … manifest`, `egencache`), and for managed Gentoo tree sync (`git` clone and fetch, `gpg` verify and key refresh, binhost `Packages` header, registry digest) via injectable command and HTTP fakes; GitHub, npm registry, and go.mod-at-tag HTTP client paths with fake HTTP responses, including `github-token` setter probe paths (assets repo GET, empty origin `POST /releases` 422 vs 403, extra owned-repo names that MUST NOT fail the probe), GitMv `/releases/latest` 403 that MUST NOT fall back to `/tags`, Statuspage `summary.json` and `GET /rate_limit` health fakes (remaining 0, 401, component outage, Statuspage fetch failure), and the `api.github.com` latch, without live GitHub or live Statuspage.
6. **Agent edges** — SSH agent session lifecycle and GPG readiness process edges via injectable fakes without requiring an interactive TTY or pinentry UI for the coverage gate.
7. **Smoke** — run planning from controlled temporary trees (lanes served, distinct ceilings, no-lane and keyword-skip cases), runtime floor readers for each DepsAndAssets ecosystem, the smoke image recipe and build decision, the tree snapshot and smoke container process adapters (create, exec, network attach and detach, removal, leftover sweep), and the check interpreter (expectations, timeouts, network declaration, result lines), all via injectable command fakes without a Docker daemon; and a check that the smoke definitions cover exactly the packages with a hardcoded update policy.

#### Scenario: Coverage entrypoint runs required surface categories

- **WHEN** the coverage entrypoint completes successfully
- **THEN** Unit and Integration suites have executed product paths spanning pure/CLI, ecosystem builders, check/plan, materialize/apply, process/HTTP adapters, agent edges, and smoke as listed above

#### Scenario: Smoke tests need no Docker daemon

- **WHEN** the smoke tests run in the quality gate on a host without Docker
- **THEN** they pass using injected command fakes

#### Scenario: No live network for the coverage gate

- **WHEN** coverage-oriented suite tests for builders, plan/check, materialize, HTTP clients, token probe, GitHub health, and agents run in the quality gate
- **THEN** they complete without calling public registries, live GitHub APIs, live Statuspage, the Gentoo git mirror, Gentoo keyservers or binhost, or interactive pinentry for success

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

### Requirement: The suite does not depend on free disk space

The result of the test suite SHALL NOT depend on how much space is free on the temp filesystem, as long as the files that the tests write fit. A test of a free-space refusal SHALL use an injected measurement.

#### Scenario: Small temp filesystem

- **WHEN** the suite runs with less space free on the temp filesystem than any deps builder needs
- **THEN** every test passes that passes with plenty of free space

#### Scenario: Builder refuses for lack of space

- **WHEN** a test gives a deps builder an injected measurement below what the build still needs after the clone
- **THEN** the builder fails with the free-space error and runs no later step, however much space the host has

### Requirement: Stand-ins for tool output are captured from the tool

A committed fixture that stands for the output of uv or pdm, or for a response of the PyPI API, SHALL be captured from that source. It MAY be trimmed. Its directory SHALL state the version of the tool or the address of the response, the command, and what was trimmed.

#### Scenario: Contributor needs a new lock form

- **WHEN** a contributor adds a test for a form of `uv.lock` that no fixture has
- **THEN** the fixture notes tell them which uv version and command produced the existing files, so that they can capture the new one the same way

### Requirement: Property tests are repeatable in the gate

Property tests SHALL run with a fixed seed and 1,000 cases each unless the run states others, so that two runs on the same sources test the same inputs. A property that checks how often a form occurs MAY run more cases until the answer is certain. A failing property SHALL print a reduced input and the value that repeats the failure. An explicit seed or number of cases on the command line or in the environment SHALL win over the default.

#### Scenario: Gate runs twice

- **WHEN** the coverage gate runs twice on unchanged sources
- **THEN** every property tests the same inputs in both runs
- **AND** the property tests add no difference to the coverage counts

#### Scenario: Explicit seed

- **WHEN** a contributor passes another seed on the command line
- **THEN** the properties run with that seed

### Requirement: Property tests cannot pass without the cases they are for

A property whose inputs could miss the forms that it exists to test SHALL state how often each of those forms has to occur, and SHALL fail when they occur too rarely.

#### Scenario: Generator stops producing a form

- **WHEN** a change to a generator makes it produce only double-quoted assignments
- **THEN** the property for assignment forms fails and names the missing form

### Requirement: Faults found by a property get an example test

A fault that a property or a comparison with a reference finds SHALL also get an example test with a small input, so that it stays covered when the generators or the seed change.

#### Scenario: Fault is fixed

- **WHEN** a contributor fixes a fault that a random run found
- **THEN** the same change adds an example test that fails without the fix

### Requirement: Reference answers are stored

Tests that compare the program with another implementation SHALL read that implementation's answers from committed fixtures. The suite SHALL NOT run it. The fixture directory SHALL state the tool, its version and the command that produced each table. Where the program differs on purpose, the test SHALL name the difference.

#### Scenario: Host without the reference tools

- **WHEN** the suite runs on a host without Python and Portage and without a network
- **THEN** the comparisons with their stored answers still run and pass

#### Scenario: Intended difference

- **WHEN** the stored answers say that Portage orders `1.0` before `1.0.0`
- **THEN** the test states that the program treats them as equal on purpose
