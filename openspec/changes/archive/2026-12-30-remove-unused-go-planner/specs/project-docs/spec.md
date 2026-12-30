# Spec Delta

## MODIFIED Requirements

### Requirement: README documents run outcomes and failure reasons

The run-metrics section of `README.md` SHALL list the `outcome` values of `run_end` with their meanings, and SHALL describe `reason`, the `log` event with its `level` values, and the redaction and length limit of recorded messages. It SHALL state that these outcome meanings hold from `schema` 3 on and that in older runs `completed` can also mean a non-zero exit. It SHALL state that only runs with `schema` 3 or lower can have `slot.wait` spans of kind `work`.

#### Scenario: Operator looks up why a past run failed

- **WHEN** an operator reads the run-metrics section of `README.md` to diagnose a failed run
- **THEN** it says that `run_end` carries the `reason`, and that `log` events carry each error and warning

#### Scenario: Operator compares old and new runs

- **WHEN** an operator compares outcomes across `schema` 2 and later runs
- **THEN** the section says how the meaning of `completed` differs between them

#### Scenario: Operator compares slot waits of old and new runs

- **WHEN** an operator finds `slot.wait` spans of kind `work` in an old run and none in a new one
- **THEN** the section says that they end with `schema` 4 and that the limit they measured is gone
