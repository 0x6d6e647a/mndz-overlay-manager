# Spec Delta

## ADDED Requirements

### Requirement: Gates are read without a build container

When a `dev-util/gastown` apply reuses published release assets, the program SHALL read the files that hold the Dolt and Beads gates the way `upstream-files` specifies, and SHALL NOT need a clone or a build container for them. A file that cannot be fetched SHALL fail the unit before overlay mutation, and the error SHALL give the reason.

#### Scenario: New revision of a published version

- **WHEN** `update` publishes `gastown-1.2.1-r1`, whose vendor tarball is already released, and no package of the run needs a build container
- **THEN** the gates are read from tag `v1.2.1` and the revision goes to its smoke gate

#### Scenario: Gate file cannot be fetched

- **WHEN** GitHub answers every attempt for `internal/deps/dolt.go` with HTTP 502
- **THEN** the Gas Town unit fails without an overlay change
- **AND** the error says that the dependency gates could not be read, and why
