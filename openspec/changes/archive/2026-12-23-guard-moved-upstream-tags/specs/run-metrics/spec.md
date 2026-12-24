# Spec Delta

## ADDED Requirements

### Requirement: Upstream tag findings are recorded

Each skipped version and each moved or missing tag that a recorded run reports SHALL be written once as an `upstream_tag` event with `package`, `version`, `tag`, `reason` (`no-release`, `moved` or `missing`), `level` (`info` or `warning`) and whether it came from the check cache. A `no-release` event SHALL include the commit's date when known. A `moved` event SHALL include the recorded and current commits. The event SHALL be written whatever the log level.

#### Scenario: Skipped version at info level

- **WHEN** `outdated` skips a version whose tag is two hours old, at the default log level
- **THEN** `run.jsonl` has an `upstream_tag` event with reason `no-release` and level `info`

#### Scenario: Moved tag

- **WHEN** `update` reports a moved tag
- **THEN** its event has reason `moved` and both commits

### Requirement: Upstream tag totals are counted

The `run_end` counters of `outdated`, `update` and `rebuild` SHALL include the number of versions skipped for lack of a full release and the number of versions whose tag has moved or is missing.

#### Scenario: Nothing found

- **WHEN** `outdated` finds no such version
- **THEN** both counters are `0`

## MODIFIED Requirements

### Requirement: Work commands record a run by default

When the operator runs `outdated`, `update`, `rebuild`, `gencache`, `smoke`, or `eclean` without `--no-metrics`, the program SHALL record that run to a run metrics directory. `list` and `github-token` SHALL NOT record a run.

#### Scenario: Update records a run

- **WHEN** the operator runs `update` with no `--no-metrics`
- **THEN** a new run metrics directory exists after the command finishes
- **AND** it contains a `run.jsonl` file for that run

#### Scenario: Smoke records a run

- **WHEN** the operator runs `smoke` with no `--no-metrics`
- **THEN** a new run metrics directory whose name ends in `-smoke` exists after the command finishes

#### Scenario: List does not record

- **WHEN** the operator runs `list`
- **THEN** no run metrics directory is created for that invocation

#### Scenario: Rebuild records a run

- **WHEN** the operator runs `rebuild opencode` with no `--no-metrics`
- **THEN** a new run metrics directory whose name ends in `-rebuild` exists after the command finishes

### Requirement: Event file is JSON Lines with a schema version

`run.jsonl` SHALL contain one JSON object per line. Every object SHALL have an `ev` field naming the event kind (`run_start`, `span_start`, `span_end`, `sample`, `container`, `priority`, `counts`, `interrupt`, `log`, `upstream_tag`, `run_end`). Every object except `run_start` SHALL have `t_ns`, the monotonic nanoseconds since the run started. The `run_start` line SHALL be first and SHALL carry `schema`, an integer format version, which is 3.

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

### Requirement: Early exit ends when a command's own work begins

A non-zero exit SHALL be recorded as `early-exit` until the command's own work begins, and as `failed` afterwards. Work begins when `update` or `rebuild` starts its package units, `smoke` its first item, `gencache` its first package, `eclean` its removals, and `outdated` its package checks. Planning progress, prerequisite checks and image builds before the first smoke item SHALL NOT count as work.

#### Scenario: Signing unlock fails

- **WHEN** `update` has work, and the signing key cannot be unlocked before any package unit starts
- **THEN** `run_end` records outcome `early-exit`

#### Scenario: Every package fails planning

- **WHEN** planning fails for every selected package of an `update`, and no refusal stops the run
- **THEN** `run_end` records outcome `failed` and `reason` names the packages

#### Scenario: Smoke image cannot be built

- **WHEN** `smoke` exits with status `1` because its image build failed
- **THEN** `run_end` records outcome `early-exit`

#### Scenario: Gencache stops at a package

- **WHEN** `gencache` exits with status `1` because cache generation failed for a package
- **THEN** `run_end` records outcome `failed`

#### Scenario: Eclean refuses the system distfiles directory

- **WHEN** `eclean` refuses because its path is the system Portage `DISTDIR`
- **THEN** `run_end` records outcome `early-exit`
