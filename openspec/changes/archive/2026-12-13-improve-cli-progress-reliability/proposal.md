# Proposal

## Why

A two-slot update showed fifteen RUNNING packages while thirteen were waiting, and its shared image build looked idle for minutes. Repeated terminal layout changes also merged rows and left old headers visible, making it hard to tell which work was still active.

## What Changes

- Keep inline progress readable through repeated resizing, zoom, splits, pause and cleanup. Protect preceding output and scrollback even when the terminal has moved old rows beyond reach.
- Show execution and compression grants in the update apply header. Separate executing packages from suspended ones, explain the current wait and show elapsed time for actions and waits lasting at least 30 seconds.
- Hide suspended bars, resume their counters and clear completed fractions when a different operation begins, including prune after materialization.
- Present materialize image preparation as real work across shared, sequential and node-gyp bootstrap paths. Show completed preparation steps and live Docker activity where available.
- Exercise these behaviors with deterministic checks, isolated terminal tests and documented real-terminal verification.

## Non-goals

Keep scheduling, fairness, priority, capacity, provider fallback, package selection and failure handling unchanged. Exclude standalone smoke and tools image reporting, a full-screen interface, new flags and terminal-specific production integrations.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `cli-activity` — Define resize recovery, grant-aware update rows and utilization, elapsed durations, operation boundaries and materialize image activity.

## Impact

The existing CLI progress hosts, execution pool, update apply and gate paths, image preparation and measured subprocess output handling need to cooperate. Preserve concurrency, image and metrics contracts, including cancellation, diagnostics and noninteractive behavior. Update README guidance and tests. No new runtime terminal dependency or metrics schema change is planned.
