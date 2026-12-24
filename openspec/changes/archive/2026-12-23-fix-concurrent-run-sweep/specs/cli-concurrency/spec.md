# Spec Delta

## ADDED Requirements

### Requirement: Package container removal is confirmed

When Docker reports an error for the removal of a smoke or materialize container, the program SHALL wait up to 60 seconds for Docker to stop listing that container. If it does, the removal SHALL count as successful. A failed listing SHALL NOT count as confirmation.

#### Scenario: Removal already in progress

- **WHEN** removing a container fails because its removal is already in progress, and the container disappears 5 seconds later
- **THEN** the removal counts as successful and other packages start their containers normally

#### Scenario: Container already gone

- **WHEN** removing a container fails and the first listing no longer shows it
- **THEN** the program continues without further waiting

#### Scenario: Second stop press during the wait

- **WHEN** the operator presses Ctrl-C twice while a removal is being confirmed
- **THEN** the wait ends and the shutdown continues

### Requirement: Unconfirmed removal blocks new package containers

When a package container is still listed after the wait, or its absence cannot be confirmed, `update` SHALL log a warning naming it and SHALL start no further smoke or materialize container in that run. Containers already running SHALL continue. A unit that then needs a container SHALL fail with a message saying its container was not started and naming the unconfirmed one. Standalone `smoke` SHALL log the warning and continue.

#### Scenario: Stuck container

- **WHEN** Docker still lists a finished unit's container after 60 seconds while another unit's gate is running
- **THEN** the running gate continues
- **AND** a unit that has not started its container fails, naming the stuck container

#### Scenario: Stuck container in standalone smoke

- **WHEN** Docker still lists a finished run's container after 60 seconds and `smoke` has more runs planned
- **THEN** a warning names the container and the next run starts

### Requirement: Cleanup does not change a finished result

The result of a smoke run or a materialization SHALL be decided by its own work. A failure to remove its container SHALL be reported separately. It SHALL NOT turn a pass into a failure, replace the text of an earlier failure, or change the command's exit status by itself.

#### Scenario: Last run passed

- **WHEN** a unit's final gated run passes and its container's removal cannot be confirmed
- **THEN** the gate passes and the unit goes on to publish and commit
- **AND** a warning names the container

#### Scenario: Build failed and cleanup failed

- **WHEN** a run fails in its package step and its container's removal also fails
- **THEN** the run is reported as `fail: build` with the build's own reason
