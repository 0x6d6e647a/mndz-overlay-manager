# Spec Delta

## ADDED Requirements

### Requirement: A clean tree is checked too

The quality check entrypoint SHALL run or reuse the build, coverage, stan and weeder steps even when no file differs from the last commit. Format verification and hlint check changed files, so on a clean tree they MAY have nothing to check.

#### Scenario: Clean tree without a recorded pass

- **WHEN** a contributor runs `just check` on a clean tree and the build, coverage, stan and weeder steps have no recorded pass for its content
- **THEN** all four steps run
- **AND** the check fails when one of them fails

#### Scenario: Clean tree with recorded passes

- **WHEN** a contributor commits right after a green `just check` and runs `just check` again
- **THEN** the build, coverage, stan and weeder steps are reported as previously passed and do not rerun
