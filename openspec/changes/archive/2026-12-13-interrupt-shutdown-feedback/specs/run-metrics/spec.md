# Spec Delta

## ADDED Requirements

### Requirement: Stop signals are recorded

During `update`'s package work, each Ctrl-C, SIGTERM or hangup the program counts as a stop press SHALL be recorded as an `interrupt` event. The event SHALL carry the signal name (`INT`, `TERM` or `HUP`) and the press count after that signal. It SHALL be written when the signal arrives, before the shutdown it starts.

#### Scenario: Two presses are recorded

- **WHEN** the operator presses Ctrl-C twice during package work
- **THEN** `run.jsonl` has two `interrupt` events with `signal` `INT` and `count` 1 and 2, in that order

#### Scenario: Hangup then SIGTERM

- **WHEN** the terminal hangs up during package work and the process later receives SIGTERM
- **THEN** `run.jsonl` has an `interrupt` event with `signal` `HUP` and `count` 1, and one with `signal` `TERM` and `count` 2

### Requirement: Interrupted runs record how far stopping got

A `run_end` with outcome `interrupted` SHALL carry `shutdown`. Its value is `complete` when every stopping step ran, `skipped-cleanup` when a second press skipped cleanup and units were still held, or `abandoned` when a third press quit at once. An abandoned run SHALL write its `run_end` before exiting, and MAY omit the resource and runtime totals it cannot gather in time.

#### Scenario: Shutdown depth is recorded

- **WHEN** the operator presses Ctrl-C once during package work and the run stops normally
- **THEN** `run_end` records outcome `interrupted` and `shutdown` `complete`

#### Scenario: Abandoned run still has a footer

- **WHEN** the operator presses Ctrl-C three times during package work
- **THEN** the last line of `run.jsonl` is a `run_end` with outcome `interrupted`, exit status `130` and `shutdown` `abandoned`

## MODIFIED Requirements

### Requirement: Event file is JSON Lines with a schema version

`run.jsonl` SHALL contain one JSON object per line. Every object SHALL have an `ev` field naming the event kind (`run_start`, `span_start`, `span_end`, `sample`, `container`, `priority`, `counts`, `interrupt`, `run_end`). Every object except `run_start` SHALL have `t_ns`, the monotonic nanoseconds since the run started. The `run_start` line SHALL be first and SHALL carry `schema`, an integer format version, which is 2.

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

#### Scenario: Interrupt event is additive

- **WHEN** a recorded run includes an `interrupt` event or a `run_end` with a `shutdown` field
- **THEN** `schema` is the same as for runs without them
