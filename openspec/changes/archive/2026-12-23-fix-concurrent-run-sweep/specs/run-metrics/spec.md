# Spec Delta

## ADDED Requirements

### Requirement: Sweep results are recorded

For each container or tree snapshot a sweep examines, except those of the command itself, the program SHALL record one `sweep` event. It SHALL give the kind of item, its name, its owner's run id and process id when known, whether it was removed, kept, or could not be removed, and the cause of that decision. A failed removal SHALL include its reason.

#### Scenario: Leftover removed

- **WHEN** a recorded command removes a container whose owner no longer runs
- **THEN** `run.jsonl` has one `sweep` event naming the container and its owner's run id and process id, with result `removed` and cause `owner-gone`

#### Scenario: Overlapping command

- **WHEN** a recorded `smoke` starts while an `update` has two containers running
- **THEN** `run.jsonl` has a `sweep` event with result `kept` for each of them
- **AND** nothing about them is logged

#### Scenario: Own containers

- **WHEN** `update` sweeps while its own Portage tools container is running
- **THEN** no `sweep` event is recorded for that container

## MODIFIED Requirements

### Requirement: Event file is JSON Lines with a schema version

`run.jsonl` SHALL contain one JSON object per line. Every object SHALL have an `ev` field naming the event kind (`run_start`, `span_start`, `span_end`, `sample`, `container`, `priority`, `counts`, `interrupt`, `sweep`, `log`, `upstream_tag`, `run_end`). Every object except `run_start` SHALL have `t_ns`, the monotonic nanoseconds since the run started. The `run_start` line SHALL be first and SHALL carry `schema`, an integer format version, which is 3.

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

#### Scenario: Sweep event is additive

- **WHEN** a recorded run includes a `sweep` event
- **THEN** `schema` is the same as for runs without one
