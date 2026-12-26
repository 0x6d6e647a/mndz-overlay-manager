# Spec Delta

## ADDED Requirements

### Requirement: Cargo condition forms that Cargo accepts

The Cargo tag-floor walk and the source-tree harvest SHALL evaluate a `cfg` condition whose `any`, `all` or `not` list ends with a comma like the same condition without that comma. `cfg(true)` SHALL hold for every family and `cfg(false)` for none.

#### Scenario: Comma at the end of the list

- **WHEN** a path crate that declares `1.93` is reachable only through `cfg(any(unix,))` and the rest of the active set declares `1.91`
- **THEN** the candidate is complete and the planned tag floor is `1.93.0`

#### Scenario: Condition that never holds

- **WHEN** a path crate that declares `1.99` is reachable only through `cfg(false)` and the rest of the active set declares `1.91`
- **THEN** the candidate is complete and the planned tag floor is `1.91.0`
