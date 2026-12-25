# Spec Delta

## ADDED Requirements

### Requirement: Unreadable versions are recorded

Each version that a recorded `outdated` or `update` run reports as skipped because its runtime requirement could not be read SHALL be written once as an `unreadable_version` event with `package`, `version`, `reason` and `from_cache` (whether it came from the check cache). The event SHALL be written whatever the log level. The `run_end` counters of `outdated`, `update` and `rebuild` SHALL include the number of these versions.

#### Scenario: Several versions in one package

- **WHEN** `outdated` skips 27 unreadable versions of one package at the default log level
- **THEN** `run.jsonl` has 27 `unreadable_version` events, each with its own version and reason
- **AND** the counter is `27`

#### Scenario: Nothing skipped

- **WHEN** `update` skips no unreadable version
- **THEN** the counter is `0`

## MODIFIED Requirements

### Requirement: Event file is JSON Lines with a schema version

`run.jsonl` SHALL contain one JSON object per line. Every object SHALL have an `ev` field naming the event kind (`run_start`, `span_start`, `span_end`, `sample`, `container`, `priority`, `counts`, `interrupt`, `sweep`, `log`, `upstream_tag`, `unreadable_version`, `run_end`). Every object except `run_start` SHALL have `t_ns`, the monotonic nanoseconds since the run started. The `run_start` line SHALL be first and SHALL carry `schema`, an integer format version, which is 3.

#### Scenario: First line is the header

- **WHEN** a recorded run's `run.jsonl` is read
- **THEN** its first line has `"ev":"run_start"` and an integer `schema`
- **AND** every other line has an `ev` and a non-negative integer `t_ns`

#### Scenario: Unknown fields are additive

- **WHEN** a later build adds a new span name or a new attribute to an existing event
- **THEN** `schema` does not change

#### Scenario: Priority event is additive

- **WHEN** a recorded run includes a `priority` event
- **THEN** `schema` is the same as for runs without one

#### Scenario: Counts moved out of the header

- **WHEN** a recorded run's header is read
- **THEN** it has no `jobs`, `net_jobs`, `make_jobs` or `xz_threads` field and no `*_source` field
- **AND** its `schema` is 2 or later

#### Scenario: Interrupt event is additive

- **WHEN** a recorded run includes an `interrupt` event or a `run_end` with a `shutdown` field
- **THEN** `schema` is the same as for runs without them

#### Scenario: Outcome labels are told apart by schema

- **WHEN** a recorded run's header has `schema` 3
- **THEN** a `run_end` outcome of `completed` means exit status `0`
- **AND** in a run with `schema` 2 it can also mean a non-zero exit status

#### Scenario: Upstream tag event is additive

- **WHEN** a recorded run includes an `upstream_tag` event
- **THEN** `schema` is the same as for runs without one

#### Scenario: Unreadable version event is additive

- **WHEN** a recorded run includes an `unreadable_version` event
- **THEN** `schema` is the same as for runs without one

#### Scenario: Sweep event is additive

- **WHEN** a recorded run includes a `sweep` event
- **THEN** `schema` is the same as for runs without one
