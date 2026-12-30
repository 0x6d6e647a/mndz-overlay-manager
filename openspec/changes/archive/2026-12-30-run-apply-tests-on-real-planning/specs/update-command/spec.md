# Spec Delta

## ADDED Requirements

### Requirement: Update names a package that is ahead of upstream

When the newest local version of a `GitMvAndManifest` package without release channels is newer than upstream's latest version, `update` SHALL soft-skip the package with a warning that it is ahead of upstream and names both versions. It SHALL NOT say that the package is at the latest version. When the package also waits for an architecture as specified by `update-source`, `update` SHALL log that warning as well.

#### Scenario: Local version is newer than upstream

- **WHEN** `dev-lang/bun-bin` is at `1.5.0`, upstream's latest version is `1.4.4`, and the user runs `update`
- **THEN** the log has the warning `dev-lang/bun-bin: local version is ahead of upstream (1.5.0 > 1.4.4)`
- **AND** the ebuild stays as it is, and the package alone does not cause a non-zero exit status

#### Scenario: Ahead of upstream and waiting for an architecture

- **WHEN** `dev-util/grok-bot-bin` is at `1.16.0`, the amd64 feed reports `1.17.0`, the arm64 feed reports `1.15.0`, and the user runs `update`
- **THEN** the log has the warning `dev-util/grok-bot-bin: using 1.15.0 until every architecture has a newer version (amd64 1.17.0, arm64 1.15.0)`
- **AND** the log has the warning `dev-util/grok-bot-bin: local version is ahead of upstream (1.16.0 > 1.15.0)`

#### Scenario: Local version is upstream's latest

- **WHEN** a package's newest local version is upstream's latest version and it does not wait for an architecture
- **THEN** `update` soft-skips it as already at the latest upstream version
