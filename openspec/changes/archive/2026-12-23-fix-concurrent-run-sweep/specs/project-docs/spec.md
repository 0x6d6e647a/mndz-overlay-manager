# Spec Delta

## ADDED Requirements

### Requirement: README documents overlapping commands and leftovers

`README.md` SHALL state that commands may overlap and that a command never removes the containers or tree snapshots of another live one. It SHALL state how leftovers are recognised and that each removal is logged as a warning. It SHALL warn that binaries built before owner start times were recorded can still remove the containers of newer ones.

#### Scenario: Operator runs smoke during an update

- **WHEN** an operator reads `README.md` to learn whether `smoke` can run during `update`
- **THEN** it says that this is safe, and that older copies of the binary must be rebuilt or deleted first

### Requirement: README documents container failures

`README.md` SHALL describe the `container` stage and hold reason, how they differ from a package failure, the `held.json` versions that carry the reason, the 60-second wait for an unconfirmed removal and its effect on the rest of an `update`, and the `sweep` metrics event.

#### Scenario: Operator reads a container failure

- **WHEN** a unit is held with reason `container` and the operator reads `README.md`
- **THEN** it explains that the container failed or was stopped, not the package, and that running the package's update again is the next step
