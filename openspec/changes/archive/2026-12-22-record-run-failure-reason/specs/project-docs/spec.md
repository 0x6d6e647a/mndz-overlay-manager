# Spec Delta

## ADDED Requirements

### Requirement: README documents run outcomes and failure reasons

The run-metrics section of `README.md` SHALL list the `outcome` values of `run_end` with their meanings, and SHALL describe `reason`, the `log` event with its `level` values, and the redaction and length limit of recorded messages. It SHALL state that `schema` 3 marks these outcome meanings and that in older runs `completed` can also mean a non-zero exit.

#### Scenario: Operator looks up why a past run failed

- **WHEN** an operator reads the run-metrics section of `README.md` to diagnose a failed run
- **THEN** it says that `run_end` carries the `reason`, and that `log` events carry each error and warning

#### Scenario: Operator compares old and new runs

- **WHEN** an operator compares outcomes across `schema` 2 and `schema` 3 runs
- **THEN** the section says how the meaning of `completed` differs between them
