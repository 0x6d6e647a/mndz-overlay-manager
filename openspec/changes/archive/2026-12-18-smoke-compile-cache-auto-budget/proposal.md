# Proposal

## Why

The 24 GiB default repeatedly evicts recently built packages, including packages about to run in the same command. On 18 December, `update` removed 33 caches (17.7 GiB), then rebuilt both `dev-db/dolt` caches without telling the operator what cleanup had cost.

## What Changes

- Default `smoke-compile-cache-max-size` to `"auto"`. Size the combined native and prefix cache from filesystem capacity, available space and fourteen days of demand, including recently evicted entries.
- Honor explicit sizes with their existing 2 GiB free-space reserve. Warn at each cleanup when the configured size exceeds the automatic budget.
- Protect planned smoke runs and every update package needing work from budget eviction. Log removals and explain any remaining excess.
- Remember budget evictions in the volumes. Count the first actual reuse of each evicted package and type, even across concurrent commands, multiple lanes or repeated gates.
- After the last run, give rate-limited advice when recent demand exceeds the budget and cleanup discards young caches or runs encounter recent evictions.
- Record the cleanup decision, per-run cache size and re-creation, and final advice outcome.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `smoke-compile-cache` governs automatic sizing, overrides, protection, eviction history and operator warnings for standalone and gated runs.
- `run-metrics` records the evidence for budget decisions and distinguishes planned reuse from actual re-creation and delivered advice.

## Impact

Commands without an explicit size may retain more or less data than 24 GiB. Setting `"24GiB"` restores the previous size policy. The affected areas are config parsing, cache helpers and planning, run setup and reporting, gate and summary logging, metrics, tests and the README. The existing volumes gain small removal markers and the smoke cache directory gains a repeat stamp. No new service or dependency is required.

## Non-goals

- No enforcement during builds, extra cleanup before image checks, Go size cap or new tuning keys.
- No sharing across smoke types or with image builds, changes to package selection, or changes to stdout results.
- Preserve cache opt-out and reset, idle expiry, per-package limits, isolation, cancellation and cleanup-failure handling.
