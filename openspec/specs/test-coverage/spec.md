# test-coverage Specification

## Purpose

Haskell Program Coverage (HPC) instrumentation and reporting for the tasty suite: Overall / Unit / Integration breakdowns, product-module scope with scaffolding excludes, human and machine report artifacts, a debug coverage flavor as the gate with a separate optimized coverage command, and coverage gate success without numeric floors.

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

Scored coverage SHALL include product modules under the library (`src/`) and, when instrumented and present in the coverage map, executable modules under `app/`. Modules that exist solely as test scaffolding or injectability seams under the library (including apply test-support modules) SHALL be excluded from the scored product denominator. The exclude list SHALL be documented next to the coverage entrypoint or in contributor documentation.

#### Scenario: TestSupport not in product denominator

- **WHEN** overall product coverage percentages are computed
- **THEN** apply test-support scaffolding modules (including `Update.Apply.TestSupport` when present) are not counted in the denominator of those product percentages

#### Scenario: Library product modules are in scope

- **WHEN** overall product coverage percentages are computed
- **THEN** non-excluded library modules under `src/` that appear in the HPC map are included in the scored set

### Requirement: Human and machine report artifacts

The coverage entrypoint SHALL produce:

1. **Human-oriented** HPC markup (HTML or equivalent) for inspecting uncovered expressions.
2. **Machine-readable** summary suitable for later floor/ratchet tooling and for printing a concise table in gate logs.

Generated coverage outputs SHALL be written under a repository-documented location that is gitignored. The project SHALL NOT require committing HTML markup or `.tix` files for this capability.

#### Scenario: HTML markup is generated

- **WHEN** the coverage entrypoint completes successfully
- **THEN** markup output exists under the documented coverage output directory

#### Scenario: Machine summary is generated

- **WHEN** the coverage entrypoint completes successfully
- **THEN** a machine-readable summary file exists under the documented coverage output directory and includes Overall, Unit, and Integration metrics

#### Scenario: Generated coverage is not versioned

- **WHEN** coverage artifacts are written to the documented output directory
- **THEN** that directory (or those artifact patterns) is ignored by git

### Requirement: Success without numeric floors

Successful completion of the coverage entrypoint SHALL mean: coverage-enabled tests exit successfully, and the required human and machine reports are produced. The coverage entrypoint SHALL NOT fail solely because a coverage percentage is below a numeric floor or differs from a baseline. Numeric floors and ratchet policy are outside this capability’s requirements.

#### Scenario: High coverage is not required for success

- **WHEN** tests pass under coverage and reports are written, regardless of percentage values
- **THEN** the coverage entrypoint exits successfully with respect to floor policy (no floor check)

#### Scenario: Missing reports fail the entrypoint

- **WHEN** coverage-enabled tests pass but required report artifacts cannot be produced
- **THEN** the coverage entrypoint exits with a non-zero status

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

The test suite SHALL bound every test with a per-test timeout of 60 seconds by default, in every flavor and however the suite is started, including the coverage entrypoint. A test that exceeds its timeout SHALL fail, SHALL be named in the output, and SHALL make the run exit with a non-zero status. The Overall, Unit, and Integration runs SHALL all be bounded alike.

#### Scenario: A test that never finishes

- **WHEN** a test blocks forever during the coverage run
- **THEN** the run reports that test as timed out by name, the other tests still run, and the coverage entrypoint exits with a non-zero status instead of waiting indefinitely

#### Scenario: A healthy suite is unaffected

- **WHEN** every test completes within the timeout
- **THEN** the timeout produces no failure and the coverage entrypoint outcome depends only on test results and report production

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

1. **Pure and CLI** — option resolution, work-command parse edges (including `github-token` and `--force`), preflight pure helpers, version-tag and SSH-identity pure helpers, config load error messaging and path selection, overlay validation failures, GitHub token resolution edges (envelope vs plaintext vs env, env warnings, decrypt when live `api.github.com` work is required, skip-decrypt when this run will not call GitHub), `github.com` origin owner/repo parse, `mndz1.` envelope detect/round-trip with a test wrapping password, GitHub HTTP error formatting (status, JSON message, rate-limit headers), rate-limit/401 classification, and technique/ecosystem/package-key pure helpers; logging bootstrap construction for controlled verbosity and color.
2. **Ecosystem builders** — pure helpers and builder entry points for npm, bun, and cargo (and Go vendor as product exposes them) with at least one successful fake-ops path and one controlled failure path per ecosystem; equal treatment across npm/bun/cargo.
3. **Check and plan** — product Check and Deps.Plan pipelines for DepsAndAssets ecosystems Go, Npm, Bun, and Cargo with injectable fetchers/plan ops; at least one multi-package or multi-phase workflow under Integration; GitHub health skip on valid check-cache hits; command abort on fake rate-limit/401 including completed `outdated` stdout then exit `1`.
4. **Materialize and apply** — materialize/deps-and-assets apply paths for npm, bun, and cargo (and Go where residual gaps exist), including a reuse path when the product defines one; multi-package apply orchestration under Integration with jobs=1 and jobs greater than 1; content-fix check paths for Go, Npm, Bun, and Cargo on controlled temporary trees.
5. **Process adapters and HTTP** — production process adapters for ecosystem builders, for the Portage tools container (`ebuild … manifest`, `egencache`), and for managed Gentoo tree sync (`git` clone and fetch, `gpg` verify and key refresh, binhost `Packages` header, registry digest) via injectable command and HTTP fakes; GitHub, npm registry, and go.mod-at-tag HTTP client paths with fake HTTP responses, including `github-token` setter probe paths (assets repo GET, empty origin `POST /releases` 422 vs 403, extra owned-repo names that MUST NOT fail the probe), GitMv `/releases/latest` 403 that MUST NOT fall back to `/tags`, Statuspage `summary.json` and `GET /rate_limit` health fakes (remaining 0, 401, component outage, Statuspage fetch failure), and the `api.github.com` latch, without live GitHub or live Statuspage.
6. **Agent edges** — SSH agent session lifecycle and GPG readiness process edges via injectable fakes without requiring an interactive TTY or pinentry UI for the coverage gate.
7. **Smoke** — run planning from controlled temporary trees (lanes served, distinct ceilings, no-lane and keyword-skip cases), runtime floor readers for each DepsAndAssets ecosystem, the smoke image recipe and build decision, the tree snapshot and smoke container process adapters (create, exec, network attach and detach, removal, leftover sweep), and the check interpreter (expectations, timeouts, network declaration, result lines), all via injectable command fakes without a Docker daemon; and a check that the smoke definitions cover exactly the packages with a hardcoded update policy.

Raising or reorganizing these tests SHALL NOT introduce numeric coverage floors or gate failure solely due to coverage percentages (see “Success without numeric floors”).

#### Scenario: Coverage entrypoint runs required surface categories

- **WHEN** the coverage entrypoint completes successfully
- **THEN** Unit and Integration suites have executed product paths spanning pure/CLI, ecosystem builders, check/plan, materialize/apply, process/HTTP adapters, agent edges, and smoke as listed above

#### Scenario: Smoke tests need no Docker daemon

- **WHEN** the smoke tests run in the quality gate on a host without Docker
- **THEN** they pass using injected command fakes

#### Scenario: No live network for the coverage gate

- **WHEN** coverage-oriented suite tests for builders, plan/check, materialize, HTTP clients, token probe, GitHub health, and agents run in the quality gate
- **THEN** they complete without calling public registries, live GitHub APIs, live Statuspage, the Gentoo git mirror, Gentoo keyservers or binhost, or interactive pinentry for success

#### Scenario: Floors remain unenforced after suite expansion

- **WHEN** tests pass and reports are written after suite expansion for the surfaces above
- **THEN** the coverage entrypoint does not fail because a percentage is below a floor or differs from a baseline file
