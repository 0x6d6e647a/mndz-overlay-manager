# Spec Delta

## ADDED Requirements

### Requirement: README documents stopping update

`README.md` SHALL document what the first, second and third Ctrl-C, SIGTERM or hangup each do during `update`'s package work, and that the three share one count. It SHALL also cover the stop notice, the panel's stopping state and the waiting-on report. It SHALL state that only the third press can leave overlay changes in place, which the next run's dirty preflight then names. The held-units text SHALL link to this description rather than repeat it.

#### Scenario: Operator wonders whether to press Ctrl-C again

- **WHEN** an operator reads `README.md` after pressing Ctrl-C once during `update`
- **THEN** it states that a second press skips cleanup but still holds the units in flight
- **AND** it states that a third press quits at once and may leave overlay changes in place

### Requirement: README documents shutdown in run metrics

The run-metrics section of `README.md` SHALL name the `interrupt` event and the `shutdown` field of `run_end` with its values.

#### Scenario: Operator reads an abandoned run's metrics

- **WHEN** an operator reads the run-metrics section of `README.md`
- **THEN** it names the `interrupt` event and the `shutdown` values `complete`, `skipped-cleanup` and `abandoned`
