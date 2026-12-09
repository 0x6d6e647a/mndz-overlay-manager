# Spec Delta

## ADDED Requirements

### Requirement: Update apply rows identify the current version

When an update apply row reports a step or wait tied to one exact ebuild version, its package column SHALL show `category/package-version`. For package-wide work, work spanning multiple versions, or work with no selected version, it SHALL show `category/package`.

#### Scenario: One version through apply

- **WHEN** materialize, a gate slot wait, smoke testing, or publication is for a specific version of a package
- **THEN** the row identifies that version in the package column through those stages

#### Scenario: Prune runs test different retained versions

- **WHEN** a prune gate advances from one retained ebuild to another
- **THEN** the package column identifies the version of the current smoke run
- **AND** package-wide prune work uses the unversioned package label

### Requirement: Update smoke gate actions show type and stage

A gated smoke action in update apply SHALL use `<type> smoke testing: <stage>` when the stage is known and `<type> smoke testing` otherwise. The action SHALL append the run's lane label when present. The package identity SHALL appear in the package column.

#### Scenario: Prefix dependencies on a runtime lane

- **WHEN** a prefix smoke run reports the dependencies stage on the Rust amd64 lane
- **THEN** its action reads `prefix smoke testing: dependencies (dev-lang/rust|rust-bin amd64)`

#### Scenario: Native smoke starts without a lane

- **WHEN** a native run with no lane starts before reporting a stage
- **THEN** its action reads `native smoke testing`

## MODIFIED Requirements

### Requirement: Alignment yields to single-line fit

A group SHALL use aligned columns with at least two spaces between state, package or smoke item, and action or reason when no row that fits on one line in the unaligned single-space layout would wrap. Otherwise the group SHALL use the unaligned single-space layout. Alignment SHALL NOT shorten bars below, or wrap text sooner than, the unaligned layout.

#### Scenario: Terminal too narrow for padded keys

- **WHEN** padding the widest key or using the two-space gaps would force a row onto continuation lines that would otherwise fit on one line
- **THEN** that group renders with single-space separation and the usual bar shortening

#### Scenario: Terminal wide enough

- **WHEN** the padded rows all fit on one line
- **THEN** the group renders aligned with at least two spaces between its text columns and its bars have the same width
- **AND** each step bar and its fraction retain their single-space separation
