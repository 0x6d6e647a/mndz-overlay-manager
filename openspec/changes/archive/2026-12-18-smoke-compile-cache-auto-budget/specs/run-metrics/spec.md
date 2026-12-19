# Spec Delta

## MODIFIED Requirements

### Requirement: Smoke compile cache statistics are recorded

When recording, each standalone or gated smoke run that used the compile cache SHALL record its ccache hits and misses, its Rust cache hits and misses, the number of Rust compiles that could not be cached grouped by reason, the number of Go cache entries it added, and the result of a Go trim check when one ran. Each run SHALL also record post-run cache bytes and recent re-creation. Commands SHALL record sizes before and after cleanup and the number of caches removed.

#### Scenario: Run statistics

- **WHEN** the run of `dev-util/crush-0.101.0` finishes with the compile cache on while recording
- **THEN** the run metrics for that run contain its ccache hit and miss counts and its Go cache entries added

#### Scenario: Failed trim check is recorded

- **WHEN** the Go trim check fails during a recorded smoke command
- **THEN** the run metrics record the failed check and the Go version it ran with

#### Scenario: Opt-out run

- **WHEN** the operator runs `smoke --no-compile-cache` while recording
- **THEN** no compile cache statistics are recorded for its runs

#### Scenario: Rust statistics

- **WHEN** the run of `media-gfx/cadcraft-0.20.0` finishes with the compile cache on while recording
- **THEN** the run metrics for that run contain its Rust cache hits and misses
- **AND** the counts of uncacheable Rust compiles by reason, such as binaries and proc-macros

#### Scenario: Run without Rust

- **WHEN** a run that compiled no Rust finishes with the compile cache on while recording
- **THEN** its Rust cache hits and misses are recorded as zero

#### Scenario: First use across lanes

- **WHEN** two lanes use the same package and type after a recent budget eviction
- **THEN** both `compile-cache` events retain the run span, atom and counters and add `cache_bytes` in apparent bytes
- **AND** `recreated` is true only for the first run

#### Scenario: Missing measurement

- **WHEN** the post-run size cannot be measured
- **THEN** `cache_bytes` is null with a diagnostic reason and the run outcome and available counters are preserved

#### Scenario: Recording disabled

- **WHEN** a cache-enabled run uses `--no-metrics`
- **THEN** it skips the post-run size measurement and records no events
- **AND** cache protection, marker consumption and operator warnings still apply

## ADDED Requirements

### Requirement: Cleanup records its budget decision

While recording, each successful cache cleanup for `smoke` or `update` SHALL emit one `compile-cache.cleanup` with `size_before`, `size_after`, `budget`, `packages_removed` and `removed`. It SHALL include the mode, configured and automatic budgets, limiting factor, filesystem capacity and available bytes, applicable reserve, raw recent demand, possible suggestion, removal details, planned re-creations and caches protected for this command. Sizes SHALL be bytes.

#### Scenario: Automatic budget limited by space

- **WHEN** a 100 GiB filesystem has 20 GiB available, 30 GiB cached and a 24 GiB automatic reserve
- **THEN** `budget_mode` is `auto`, `max_size` is null, `budget_bound` is `free-space` and `budget` and `auto_budget` represent 26 GiB
- **AND** `fs_size`, `fs_available`, `free_reserve`, `recent_use_14d` and `suggested_max_size` describe the decision, with no numeric suggestion represented by null

#### Scenario: Explicit budget and removals

- **WHEN** a configured size limits cleanup and a prefix cache is evicted for budget
- **THEN** `budget_mode` is `size`, `max_size` holds the configured bytes and `budget_bound` is `size`
- **AND** `removed` retains the `prefix:` label and `removed_detail` gives each cache's label, reason, bytes and last-use age in seconds when known
- **AND** `removed_for_budget_bytes` and `newest_removed_age_s` describe only budget removals

#### Scenario: Prepared cache never used

- **WHEN** a marked package is selected and held before its gate
- **THEN** cleanup lists it in `recreated` as a candidate only, separately from `kept_for_command` for live caches protected against budget eviction
- **AND** no run claims that re-creation

### Requirement: Record final compile cache advice separately

When recording completes normally after cache cleanup, a separate `compile-cache.advice` event SHALL report the actual re-creation count, recommendation if any and final advice outcome. The outcomes SHALL distinguish `logged`, `repeated` (suppressed by cooldown) and `not-due`. An interrupted command SHALL NOT claim undelivered advice was logged.

#### Scenario: Two commands finish within the cooldown

- **WHEN** two qualifying commands finish minutes apart with identical advice
- **THEN** their final events report `logged` and `repeated`, respectively

#### Scenario: Oversized override only

- **WHEN** cleanup warns about an oversized override and no churn advice qualifies
- **THEN** the final event reports `not-due`
