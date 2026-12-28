# Spec Delta

## ADDED Requirements

### Requirement: Requested upstream files are recorded

Each upstream file that a recorded run requests over the network, as specified by `upstream-files`, SHALL be written once as an `upstream_file` event with `repository`, `tag`, `path`, `host` and `result` (`fetched`, `missing` or `failed`). It SHALL carry `commit` when the file was requested by commit, and `reason` when the result is `failed`. A file read from the store SHALL NOT produce an event. The number of attempts SHALL NOT change the number of events.

#### Scenario: File fetched

- **WHEN** `outdated` fetches `crates/engine/Cargo.toml` of `storytold/designcraft` at tag `v0.23.0` from the API
- **THEN** `run.jsonl` has one `upstream_file` event with that repository, tag and path, host `api.github.com`, the commit, and result `fetched`

#### Scenario: File failed after retries

- **WHEN** a file gets HTTP 503 on all 6 attempts
- **THEN** `run.jsonl` has one `upstream_file` event for it with result `failed` and the reason

#### Scenario: Every file was stored

- **WHEN** a run finds every upstream file it needs in the store
- **THEN** `run.jsonl` has no `upstream_file` event

### Requirement: Upstream file totals are counted

The `run_end` counters of `outdated`, `update` and `rebuild` SHALL include `upstream_files.fetched`, the number of upstream files fetched over the network, and `upstream_files.reused`, the number read from the store. Both SHALL be `0` when there were none. A file that a run uses several times SHALL count once.

#### Scenario: First and second run

- **WHEN** `outdated --refresh` runs twice with an empty store and no upstream change in between
- **THEN** the first run's counters show fetched files and `0` reused
- **AND** the second run's counters show `0` fetched and the same number reused

#### Scenario: Plans come from the check cache

- **WHEN** `outdated` uses a cached plan for every package
- **THEN** both counters are `0`

## MODIFIED Requirements

### Requirement: Event file is JSON Lines with a schema version

`run.jsonl` SHALL contain one JSON object per line. Every object SHALL have an `ev` field naming the event kind (`run_start`, `span_start`, `span_end`, `sample`, `container`, `priority`, `counts`, `interrupt`, `sweep`, `log`, `upstream_tag`, `unreadable_version`, `upstream_file`, `run_end`). Every object except `run_start` SHALL have `t_ns`, the monotonic nanoseconds since the run started. The `run_start` line SHALL be first and SHALL carry `schema`, an integer format version, which is 3.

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

#### Scenario: Upstream file event is additive

- **WHEN** a recorded run includes an `upstream_file` event
- **THEN** `schema` is the same as for runs without one
