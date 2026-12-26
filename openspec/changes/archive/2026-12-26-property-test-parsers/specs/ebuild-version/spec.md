# Spec Delta

## ADDED Requirements

### Requirement: Missing trailing components count as zero

When two numeric versions have different numbers of components, comparison for updates SHALL treat the missing ones as zero. `1.0` and `1.0.0` are therefore the same version. Portage orders `1.0` before `1.0.0`. The program SHALL NOT follow it there, because upstreams tag one release both ways.

#### Scenario: One release with a short and a long tag

- **WHEN** an upstream has the tags `v1` and `v1.0.0`
- **THEN** both name the same version, and neither is newer than an ebuild of `1.0.0`

#### Scenario: Shorter version is older

- **WHEN** comparing `1.4` and `1.4.1`
- **THEN** `1.4` is less than `1.4.1`

### Requirement: Leading zeros are not kept

A numeric component SHALL be compared and rendered without leading zeros, so `2026.01.05` is the version `2026.1.5`.

#### Scenario: Calendar version with padding

- **WHEN** the version `2026.01.05` is parsed and rendered
- **THEN** the result is `2026.1.5`

#### Scenario: Padded component in a comparison

- **WHEN** comparing `1.01` and `1.1`
- **THEN** comparison reports equal

### Requirement: Numbers that are too large stay text

When a component or a revision is larger than the program can store, the version SHALL be a raw version that preserves the original string. The program SHALL NOT turn it into another number.

#### Scenario: Component of twenty digits

- **WHEN** the version string `18446744073709551616.1` is parsed
- **THEN** it renders as `18446744073709551616.1`
- **AND** comparing it with a numeric version reports incomparable
