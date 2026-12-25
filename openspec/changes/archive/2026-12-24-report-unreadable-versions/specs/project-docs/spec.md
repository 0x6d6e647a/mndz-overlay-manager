# Spec Delta

## ADDED Requirements

### Requirement: README documents unreadable versions

The `outdated` section of `README.md` SHALL explain the warning about a version whose runtime requirement cannot be read, with an example. It SHALL say that older versions are still offered, that `-v` lists every such version, and that a package fails unchanged when the version is already in the overlay. The run metrics section SHALL describe the `unreadable_version` event and its counter.

#### Scenario: Operator sees the warning

- **WHEN** an operator reads the README after a warning that a version was skipped because its requirement could not be read
- **THEN** it explains what was skipped, what is offered instead, and how to list every skipped version

#### Scenario: Operator sees the failure

- **WHEN** a package fails because the requirement of an overlay version cannot be read
- **THEN** the README explains why nothing was changed
