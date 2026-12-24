# Spec Delta

## MODIFIED Requirements

### Requirement: Gate failures are final within the command

A failed gated run SHALL NOT be retried in the same `update` command, including when it failed in its dependencies stage, because storage was exhausted, or because its container stopped. A gate that passed and then became stale is not a failed run and follows the re-gate requirement. `update` SHALL NOT estimate or reserve free space for gated builds.

#### Scenario: Mirror timeout in dependencies

- **WHEN** a gated run fails in its dependencies stage because a mirror timed out
- **THEN** the gate fails and no second attempt is made

#### Scenario: Storage exhausted

- **WHEN** a gated run's package step fails because container storage is full
- **THEN** the gate fails and other units continue

#### Scenario: A failed re-gate is final

- **WHEN** a unit's re-gate fails a gated run
- **THEN** the gate fails as for any gate failure and no further attempt is made

#### Scenario: Container removed from outside

- **WHEN** a gated run's container is removed by another program while the run is in progress
- **THEN** the gate fails, no replacement container is started for it, and other units continue
