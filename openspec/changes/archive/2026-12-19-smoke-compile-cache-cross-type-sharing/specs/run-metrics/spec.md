# Spec Delta

## ADDED Requirements

### Requirement: Runs record whether they used the shared results

When recording, each smoke run that used the compile cache SHALL record in its `compile-cache` event, as `shared`, whether it used the package's shared Go and Rust results.

#### Scenario: Prefix run with private results

- **WHEN** a recorded prefix run keeps its Go and Rust results privately because the shared results are unavailable
- **THEN** its `compile-cache` event records `shared` as false

#### Scenario: Runs using the shared results

- **WHEN** a recorded native run and a recorded prefix run both use the package's shared results
- **THEN** both `compile-cache` events record `shared` as true

## MODIFIED Requirements

### Requirement: Cleanup records its budget decision

While recording, each successful cache cleanup for `smoke` or `update` SHALL emit one `compile-cache.cleanup` with `size_before`, `size_after`, `budget`, `packages_removed` and `removed`. It SHALL include the mode, configured and automatic budgets, limiting factor, filesystem capacity and available bytes, applicable reserve, raw recent demand, possible suggestion, removal details, planned re-creations and caches protected for this command. Sizes SHALL be bytes.

#### Scenario: Automatic budget limited by space

- **WHEN** a 100 GiB filesystem has 20 GiB available, 30 GiB cached and a 24 GiB automatic reserve
- **THEN** `budget_mode` is `auto`, `max_size` is null, `budget_bound` is `free-space` and `budget` and `auto_budget` represent 26 GiB
- **AND** `fs_size`, `fs_available`, `free_reserve`, `recent_use_14d` and `suggested_max_size` describe the decision, with no numeric suggestion represented by null

#### Scenario: Explicit budget and removals

- **WHEN** a configured size limits cleanup and a package cache is evicted for budget
- **THEN** `budget_mode` is `size`, `max_size` holds the configured bytes and `budget_bound` is `size`
- **AND** `removed` labels the cache `category/package`, without a smoke type, and `removed_detail` gives each cache's label, reason, bytes and last-use age in seconds when known
- **AND** `removed_for_budget_bytes` and `newest_removed_age_s` describe only budget removals

#### Scenario: Prepared cache never used

- **WHEN** a marked package is selected and held before its gate
- **THEN** cleanup lists it in `recreated` as a candidate only, separately from `kept_for_command` for live caches protected against budget eviction
- **AND** no run claims that re-creation
