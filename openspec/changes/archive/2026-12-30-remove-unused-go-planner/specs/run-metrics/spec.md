# Spec Delta

## MODIFIED Requirements

### Requirement: Event file is JSON Lines with a schema version

`run.jsonl` SHALL contain one JSON object per line. Every object SHALL have an `ev` field naming the event kind (`run_start`, `span_start`, `span_end`, `sample`, `container`, `priority`, `counts`, `interrupt`, `sweep`, `log`, `upstream_tag`, `unreadable_version`, `upstream_file`, `run_end`). Every object except `run_start` SHALL have `t_ns`, the monotonic nanoseconds since the run started. The `run_start` line SHALL be first and SHALL carry `schema`, an integer format version, which is 4.

#### Scenario: First line is the header

- **WHEN** a recorded run's `run.jsonl` is read
- **THEN** its first line has `"ev":"run_start"` and an integer `schema`
- **AND** every other line has an `ev` and a non-negative integer `t_ns`

#### Scenario: Unknown fields are additive

- **WHEN** a later build adds a new span name or a new attribute to an existing event
- **THEN** `schema` does not change

#### Scenario: Removals raise the version

- **WHEN** a later build stops writing an event kind, a span name or a kind of `slot.wait`
- **THEN** `schema` goes up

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

- **WHEN** a recorded run's header has `schema` 3 or later
- **THEN** a `run_end` outcome of `completed` means exit status `0`
- **AND** in a run with `schema` 2 it can also mean a non-zero exit status

#### Scenario: Planning waits are told apart by schema

- **WHEN** a recorded run's header has `schema` 4 or later
- **THEN** no `slot.wait` span has kind `work`
- **AND** in a run with `schema` 3 or lower, `outdated`, `update` and `rebuild` can have such spans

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

### Requirement: Shared scheduler waits are spans

Execution, package check and plan, pack, disk admission and gate dependency waits SHALL emit slot.wait spans with kind and capacity, ending on acquisition or termination of the wait. Use jobs for execution slots, net for package check and plan slots, pack for compression, disk with device and byte demand for admission, and gate-dependency with the dependency package for gate waits.

#### Scenario: Pack slot contention is visible

- **WHEN** two units are ready to pack at the same time during `update`
- **THEN** one unit has a `slot.wait` span with kind `pack` whose duration covers the other unit's compression

#### Scenario: Gate slot wait is visible

- **WHEN** two units reach their gates at the same time during `--jobs 1 update`
- **THEN** one unit has a `slot.wait` span with kind `jobs` whose duration covers the other unit's gated runs

#### Scenario: Dependency wait is visible

- **WHEN** `codex-acp` waits at its gate for `dev-util/codex`
- **THEN** `codex-acp` has a `slot.wait` span with kind `gate-dependency` that names `dev-util/codex`

#### Scenario: Check slot wait is visible

- **WHEN** more packages than the net jobs limit are checked by `--net-jobs 2 outdated` with a cold check cache
- **THEN** a waiting package has a `slot.wait` span with kind `net` and capacity `2`
- **AND** no check wait carries kind `jobs`

#### Scenario: Plan slot wait is separate from execution slots

- **WHEN** `update` plans more packages than the net jobs limit and later gates more units than the jobs limit
- **THEN** plan waits carry kind `net` with the net jobs capacity and gate waits carry kind `jobs` with the jobs capacity
