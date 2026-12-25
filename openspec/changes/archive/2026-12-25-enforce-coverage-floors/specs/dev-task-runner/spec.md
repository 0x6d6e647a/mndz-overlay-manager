# Spec Delta

## ADDED Requirements

### Requirement: Only the full coverage recipe checks the floors

`coverage` with no pattern SHALL run the same coverage checks as the quality gate and SHALL fail when one of them fails. `coverage` with a pattern and `coverage-release` SHALL NOT fail because of a coverage percentage.

#### Scenario: Full coverage run below a floor

- **WHEN** a contributor runs `just coverage` with no pattern and coverage is below a committed floor
- **THEN** the recipe exits with a non-zero status and prints the same failure as the quality gate

#### Scenario: Pattern run reaches little code

- **WHEN** a contributor runs `just coverage Overlay` and the matching tests pass
- **THEN** the recipe exits successfully, although those tests alone cover far less than the floors
