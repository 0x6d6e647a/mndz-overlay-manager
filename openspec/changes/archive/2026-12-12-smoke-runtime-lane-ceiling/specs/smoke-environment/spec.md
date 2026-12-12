# Spec Delta

## MODIFIED Requirements

### Requirement: Runtime is capped at the run's ceiling

The container SHALL mask versions above the full ceiling including revision for each runtime, covering both Rust providers and overlay bun-bin. It SHALL require the exact ceiling unless a compiler pin specifies an atom within the cap. Plain lanes SHALL add no runtime or dependency testing accepts. Tilde lanes SHALL restrict generated runtime accepts to the exact target. Overlay and explicit definition accepts remain in effect.

#### Scenario: Tilde lane installs the tilde ceiling

- **WHEN** the tilde-lane run of a Go package has ceiling `1.27.4` and `dev-lang/go-1.27.4` is `~amd64`
- **THEN** the run builds the package with `dev-lang/go-1.27.4`

#### Scenario: Plain lane does not see newer testing versions

- **WHEN** the plain-lane run has ceiling `1.26.11` and `dev-lang/go-1.27.4` exists in the tree
- **THEN** no `dev-lang/go` version above `1.26.11` is installed in that container

#### Scenario: Stable revision remains visible

- **WHEN** the plain Node.js ceiling is 26.13.1-r1
- **THEN** the mask permits that revision and excludes later revisions
- **AND** the lane grants no testing keyword to an older Gentoo Node.js or a testing-only dependency

#### Scenario: Compile pin below the ceiling

- **WHEN** opencode pins `~dev-lang/bun-bin-1.4.4` under ceiling 1.4.5
- **THEN** installed 1.4.4-r1 satisfies the pin and 1.4.5 alone fails it
- **AND** a pin above the cap cannot waive the cap

### Requirement: Python slot of a Uv or Pdm ebuild is accepted

For Uv and Pdm, the run SHALL use stable Python in the named slot when available. Only a testing-only slot SHALL receive automatic testing acceptance for that slot and narrow discovery of required dependency keywords. Verification SHALL require the named slot without imposing an exact Python version.

#### Scenario: Testing-only slot

- **WHEN** an ebuild names Python slot `3.14` and `dev-lang/python:3.14` is `~amd64` only
- **THEN** the dependencies step can install that slot

#### Scenario: Stable Python slot

- **WHEN** slot 3.13 has a stable interpreter as well as a newer testing release
- **THEN** smoke adds no Python testing accepts and requires an installed interpreter in slot 3.13

### Requirement: Dependencies are installed first

The first installing emerge step of a run SHALL install the dependencies of the package under test and not the package itself. Gentoo packages MAY be installed from the Gentoo binhost or from the smoke binary-package volume. A failure in this step SHALL be reported as stage `dependencies`, and the package step SHALL NOT run.

#### Scenario: Dependency from the binhost

- **WHEN** a dependency has a binary package on the Gentoo binhost for the snapshot's tree
- **THEN** the dependencies step installs that binary package without compiling it

#### Scenario: Dependency failure is labeled

- **WHEN** a dependency fails to build
- **THEN** the run's result is `fail: dependencies`

### Requirement: The package under test is built from source and fetched fresh

The second installing emerge SHALL build the exact ebuild under test from source by exact version in the `mndz` repository, with an empty distfiles directory dedicated to that step. Standalone `smoke` SHALL download every distfile during the run. Gated `update` SHALL deliver staged assets as specified by `update-smoke-gate` and download every other distfile. Failures SHALL be reported at stage `build`.

#### Scenario: Dead download URL

- **WHEN** a distfile of the package under test is no longer downloadable and an earlier smoke command had fetched it
- **THEN** the run fails in the package step

#### Scenario: Exact version

- **WHEN** the run is for `dev-util/beads-1.0.4` and `1.3.4` is also on disk
- **THEN** the installed version is `1.0.4`

#### Scenario: Standalone smoke has no fetch shim

- **WHEN** the operator runs `smoke hk`
- **THEN** every assets-repository distfile of the package under test is downloaded from GitHub

## ADDED Requirements

### Requirement: Per-run keyword discovery

Each tilde or testing-only Python run SHALL probe its expected runtime, pin or slot in its own configured container before installing dependencies. Only exact dependency versions required by that target may receive the host testing keyword. A non-installing probe SHALL preserve masks, licenses and USE settings. Unresolved or unrecognized proposals SHALL fail at `dependencies` before installation.

#### Scenario: Testing libraries needed by Node.js

- **WHEN** 26.15.0 needs testing simdjson 5.4.1 on amd64 and the package under test independently needs another testing library
- **THEN** the run accepts `=dev-libs/simdjson-5.4.1 ~amd64` and grants no exception for the unrelated library

#### Scenario: Clean probe

- **WHEN** the runtime resolves without additional keywords
- **THEN** installation proceeds without generated dependency exceptions

#### Scenario: Mixed proposal

- **WHEN** a probe requests both a keyword and a USE change
- **THEN** the run rejects the entire proposal and retains the probe log

### Requirement: Cargo provider selection

Cargo runs SHALL prefer rust-bin when eligible at the exact union ceiling. Only established provider absence or incompatibility during resolution permits fallback to eligible source Rust at that ceiling. Generated exceptions SHALL cover only the selected provider and its necessary dependencies. Probe errors and installation failures SHALL NOT trigger fallback.

#### Scenario: Both providers eligible

- **WHEN** both providers satisfy the ceiling and only source Rust needs testing LLVM
- **THEN** smoke selects rust-bin without granting LLVM an exception

#### Scenario: Binary incompatible

- **WHEN** the package requires a USE setting only source Rust supplies at the ceiling
- **THEN** smoke selects source Rust before installation and retains no binary-only exceptions

#### Scenario: Binary build fails

- **WHEN** installing the selected binary provider fails
- **THEN** the run fails at dependencies without trying source Rust

### Requirement: Installed runtime verification and evidence

Standalone smoke and update gates SHALL verify the expected installed atom in the run environment after dependency installation and before package build. Missing or mismatched installations and query errors SHALL fail at `dependencies` and prevent the build. Only an explicit packaging contract may excuse absence. Run logs SHALL include the target, probe output and duration when probed, applied accepts and observed versions when queried.

#### Scenario: Silent fallback in prefix

- **WHEN** the tilde prefix run expects Node.js 26.15.0 and finds only 26.13.1-r1
- **THEN** the failure summary identifies the lane, expected and observed versions and log
- **AND** an update gate with this failure prevents publication of the unit

#### Scenario: Missing runtime

- **WHEN** dependencies succeed but no required Go runtime is installed
- **THEN** the failure names the expected atom and reports absence without installing Go separately

#### Scenario: Verified installation

- **WHEN** the selected Cargo provider is installed at the exact union ceiling
- **THEN** the run logs the provider and full version and proceeds to the package build
