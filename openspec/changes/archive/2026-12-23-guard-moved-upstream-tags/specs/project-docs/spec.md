# Spec Delta

## ADDED Requirements

### Requirement: README documents rebuild and upstream tag messages

`README.md` SHALL have a `rebuild` section that says when to use it, that it needs named `DepsAndAssets` packages, which versions it selects, that it publishes a new ebuild and assets revision, and that running it accepts the new source. The `outdated` and `update` sections SHALL explain the messages for versions without a full release and for moved tags, including the 24-hour limit.

#### Scenario: Operator sees a moved-tag warning

- **WHEN** an operator reads the README after a moved-tag warning
- **THEN** it explains the warning and shows `rebuild` with an example package

#### Scenario: Operator expects a version that is not offered

- **WHEN** an operator knows of a newer tag that `outdated` does not list
- **THEN** the README says that a full GitHub release is required and how to see the info message
