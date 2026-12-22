# Spec Delta

## ADDED Requirements

### Requirement: Failed runs record a reason

A `run_end` whose exit status is not zero and whose outcome is not `interrupted` SHALL carry `reason`, a non-empty text saying why the run failed. For a refusal it SHALL be the error text the operator saw. A `run_end` with outcome `completed` or `interrupted` SHALL NOT carry `reason`.

#### Scenario: Overlay ahead of its upstream

- **WHEN** `update` has work and refuses because the overlay branch is ahead of its upstream
- **THEN** `run_end` records outcome `early-exit`, exit status `1` and last phase `mutate`
- **AND** its `reason` is the refusal text, including the branch, its upstream and the commits it names

#### Scenario: Several target errors

- **WHEN** `update` exits because two package targets are unknown
- **THEN** `reason` contains both target errors

#### Scenario: Successful run

- **WHEN** a recorded run exits with status `0`
- **THEN** its `run_end` has no `reason`

#### Scenario: Interrupted run

- **WHEN** the operator interrupts `update` while packages are being applied
- **THEN** `run_end` records outcome `interrupted` and `shutdown`, and has no `reason`

### Requirement: Reasons for failed packages and smoke runs name them

When a run exits non-zero because packages or smoke runs failed, `reason` SHALL give how many failed and name each one once. When the whole run also failed for a reason of its own, that text SHALL come first.

#### Scenario: Two packages fail

- **WHEN** `update` applies some packages, and `dev-util/codex` and `dev-util/mise` fail
- **THEN** `run_end` records outcome `failed`
- **AND** `reason` says that 2 packages failed and names `dev-util/codex` and `dev-util/mise`

#### Scenario: Two versions of one package fail

- **WHEN** two versions of `dev-util/codex` fail in one `update`
- **THEN** `reason` names `dev-util/codex` once and counts one package

#### Scenario: Smoke run fails

- **WHEN** one of six runs of a `smoke` command fails
- **THEN** `run_end` records outcome `failed`
- **AND** `reason` says that 1 smoke run failed and names its atom and type

### Requirement: Early exit ends when a command's own work begins

A non-zero exit SHALL be recorded as `early-exit` until the command's own work begins, and as `failed` afterwards. Work begins when `update` starts its package units, `smoke` its first item, `gencache` its first package, `eclean` its removals, and `outdated` its package checks. Planning progress, prerequisite checks and image builds before the first smoke item SHALL NOT count as work.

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

### Requirement: Uncaught exceptions are recorded as crashes

When a recorded run ends with an uncaught exception that is neither an exit nor an interrupt, `run_end` SHALL record outcome `crashed`, and its `reason` SHALL be the exception's text without a call-stack backtrace. The exception SHALL still end the program as it would without metrics.

#### Scenario: Crash during package work

- **WHEN** an unexpected exception ends `update` while packages are being applied
- **THEN** `run_end` records outcome `crashed`, exit status `1` and the exception's text as `reason`

#### Scenario: Crash before package work

- **WHEN** an unexpected exception ends `update` during planning
- **THEN** `run_end` records outcome `crashed`, not `early-exit`

### Requirement: Errors and warnings are recorded as log events

Each error and warning the program logs during a recorded run SHALL be written once as a `log` event with `level` (`error` or `warning`) and `message`. It SHALL be written when the message is logged, even if the activity panel defers showing it, and even if the verbosity setting hides it. Informational and debug messages SHALL NOT be recorded.

#### Scenario: Failed smoke run leaves its cause

- **WHEN** a `smoke` run fails its check step
- **THEN** `run.jsonl` has a `log` event with level `error` whose message names the run, the cause and its log file

#### Scenario: Message deferred by the panel

- **WHEN** a warning is logged while the activity panel is open and is shown after the panel closes
- **THEN** `run.jsonl` has exactly one `log` event for it, timed when it was logged

#### Scenario: Quiet run

- **WHEN** the operator's verbosity setting hides warnings and the run logs one
- **THEN** `run.jsonl` still has a `log` event with level `warning` for it

### Requirement: Recorded messages are redacted and bounded

Before a `reason` or a `log` message is recorded, on `run_end`, on an event or on a span, the program SHALL replace known secret values with `<redacted>` and remove terminal colour codes. A text longer than 4,096 characters SHALL then be cut to its first 4,096 characters, followed by a marker giving how many were left out. Line breaks SHALL be kept.

#### Scenario: Token in an error

- **WHEN** an error text contains the GitHub token in use
- **THEN** the recorded `log` message and `reason` show `<redacted>` in its place

#### Scenario: Token across the cut

- **WHEN** a known secret starts before the 4,096th character of a longer text and ends after it
- **THEN** no part of the secret is recorded

#### Scenario: Multi-line tool error

- **WHEN** a failure text has several lines and colour codes
- **THEN** the recorded text keeps its line breaks and has no colour codes

### Requirement: Unstarted packages keep their reason

A package that fails or is skipped before its progress starts SHALL still produce a span carrying its `category/package`, the outcome and the reason.

#### Scenario: Image build fails before a package starts

- **WHEN** the materialize image cannot be built and `dev-util/hk` fails while waiting for it
- **THEN** a span for `dev-util/hk` ends with outcome `fail` and the image failure as its reason

### Requirement: Failed smoke runs end their span as failed

The span of a smoke run, standalone or gated, SHALL end with outcome `fail`, the stage it reached and the reason when the run fails, and with outcome `ok` when it passes.

#### Scenario: Check step fails

- **WHEN** a run of `dev-util/grok-bot-bin-1.6.0` fails its check step while recording
- **THEN** that run's span ends with outcome `fail` and carries the stage and the reason

### Requirement: Failed package count covers packages only

The `run_end` count of failed packages SHALL include only failures of a named package. A failure of the whole run SHALL NOT be counted as a failed package.

#### Scenario: Run-level failure is not a failed package

- **WHEN** `update` has work and stops because the signing key cannot be unlocked
- **THEN** the `run_end` counters record `0` failed packages

## MODIFIED Requirements

### Requirement: Event file is JSON Lines with a schema version

`run.jsonl` SHALL contain one JSON object per line. Every object SHALL have an `ev` field naming the event kind (`run_start`, `span_start`, `span_end`, `sample`, `container`, `priority`, `counts`, `interrupt`, `log`, `run_end`). Every object except `run_start` SHALL have `t_ns`, the monotonic nanoseconds since the run started. The `run_start` line SHALL be first and SHALL carry `schema`, an integer format version, which is 3.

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

### Requirement: Run footer

When the command finishes, including early exits and handled interrupts, the program SHALL write a `run_end` event with the exit status, an `outcome` (`completed` for exit status `0`, `early-exit`, `failed`, `crashed`, or `interrupted`), the last phase entered, total wall time, CPU time and peak resident memory for the process and its waited-for children, runtime memory and garbage-collection totals when available, and the run's counters.

#### Scenario: Early exit is recorded

- **WHEN** `update` exits with status `1` because a package target is unknown
- **THEN** `run_end` records outcome `early-exit`, exit status `1`, and the phase it stopped in

#### Scenario: Closed terminal is recorded as an interrupt

- **WHEN** the terminal running `update` closes while packages are being applied
- **THEN** `run_end` records outcome `interrupted` and exit status `130`
