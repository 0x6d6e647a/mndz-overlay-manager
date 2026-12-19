# Spec Delta

## MODIFIED Requirements

### Requirement: Compile cache volume is kept by eclean

`eclean` SHALL NOT remove or prune `mndz-smoke-compile-cache`. Removing a whole volume SHALL be a manual operator action.

#### Scenario: Eclean leaves the volume

- **WHEN** the operator runs `eclean`
- **THEN** `mndz-smoke-compile-cache` and its contents are unchanged
