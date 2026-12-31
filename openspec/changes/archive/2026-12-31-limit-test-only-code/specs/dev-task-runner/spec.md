# Spec Delta

## ADDED Requirements

### Requirement: The weeder recipe also checks test-only code

`just weeder` SHALL run the weeder step and then the test-only code step, both on the release flavor's collected files. It SHALL fail when either step fails.

#### Scenario: Test-only code fails the recipe

- **WHEN** the library holds a group of definitions over the test-only code limit, weeder itself finds nothing, and a contributor runs `just weeder`
- **THEN** the recipe fails with the message of the test-only code step

#### Scenario: Release build comes first

- **WHEN** a contributor edits a library module and runs `just weeder`
- **THEN** the release flavor is built before either step runs
