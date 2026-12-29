# Spec Delta

## ADDED Requirements

### Requirement: The arm64 build check ends with arm64 smoke tests

Every smoke type SHALL state whether it tests arm64 on an amd64 host. The arm64 build check of `dev-util/opencode` that `bun-deps-assets` specifies SHALL exist only while no smoke type does. While such a type and the build check both exist, `just check` SHALL fail with a message that names the build check as the part to remove.

#### Scenario: Only native and prefix

- **WHEN** the smoke types are native and prefix, and neither tests arm64 on an amd64 host
- **THEN** the arm64 build check runs and `just check` can pass

#### Scenario: A type that tests arm64 is added

- **WHEN** a smoke type that tests arm64 is added and the build check still exists
- **THEN** `just check` fails and says that the arm64 build check of `dev-util/opencode` must be removed

#### Scenario: A type that says nothing about arm64

- **WHEN** a smoke type is added without stating whether it tests arm64
- **THEN** `just check` fails
