## ADDED Requirements

### Requirement: Resolved counts are recorded

After the config loads and the counts are resolved, a recorded run SHALL contain one `counts` event. The event SHALL give, for each count that applies to the command (`jobs`, `net_jobs`, `make_jobs`, `xz_threads`), its resolved value and its source: `cli` when set by an option, `config` when set by a config key, or `default` otherwise. A count that does not apply to the command SHALL be absent.

#### Scenario: Outdated records net jobs only

- **WHEN** the operator runs `outdated --net-jobs 3`
- **THEN** the `counts` event records net jobs `3` with source `cli`
- **AND** the event records no jobs, make jobs or xz threads value

#### Scenario: Update records every source

- **WHEN** the config contains `jobs = 1`, and the operator runs `update --xz-threads 2` on a host with eight processors
- **THEN** the `counts` event records jobs `1` as `config`, xz threads `2` as `cli`, and net jobs `8` and make jobs `8` as `default`

#### Scenario: Counts event follows config load

- **WHEN** a recorded `update` run loads its config
- **THEN** the `counts` event is emitted after the config load and before any package work starts

## MODIFIED Requirements

### Requirement: Event file is JSON Lines with a schema version

`run.jsonl` SHALL contain one JSON object per line. Every object SHALL have an `ev` field naming the event kind (`run_start`, `span_start`, `span_end`, `sample`, `container`, `priority`, `counts`, `run_end`). Every object except `run_start` SHALL have `t_ns`, the monotonic nanoseconds since the run started. The `run_start` line SHALL be first and SHALL carry `schema`, an integer format version, which is 2.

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
- **AND** its `schema` is 2

### Requirement: Run header records host, invocation, and time tool

The `run_start` event SHALL include the run id, the command, the local start time in ISO 8601 extended form with offset, the host CPU count, kernel release, machine architecture and total memory, `--refresh` when applicable, package targets and excludes as given, the `/usr/bin/time` version, and the number of runtime capabilities. It SHALL NOT include the parallelism counts, which are recorded by the `counts` event.

#### Scenario: Invocation is reproducible from the header

- **WHEN** the operator runs `update --refresh dev-util/foo`
- **THEN** the header records command `update`, refresh `true`, and targets `["dev-util/foo"]`

#### Scenario: Outdated header records net jobs only

- **WHEN** the operator runs `outdated --net-jobs 3`
- **THEN** the header records no jobs, net jobs, make jobs or xz threads value
- **AND** the `counts` event records net jobs `3` as `cli`

#### Scenario: Update header records both limits

- **WHEN** the operator runs `update --jobs 2` on a host with eight processors
- **THEN** the header records no count values
- **AND** the `counts` event records jobs `2` as `cli` and net jobs `8` as `default`
