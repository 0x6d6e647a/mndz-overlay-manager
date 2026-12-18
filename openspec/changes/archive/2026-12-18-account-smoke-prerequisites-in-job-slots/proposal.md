# Proposal

## Why

During an update, a Gentoo tree snapshot took 89 seconds alongside a node-gyp bootstrap build while the display showed only one of two jobs in use. Uncounted smoke setup can compete with a full set of package jobs and leave operators guessing why gates are waiting.

## What Changes

- Schedule each active smoke setup operation independently under `update`'s existing jobs limit with priority for work that unlocks dependents.
- Include startup cleanup, image preparation, tree snapshot creation, native and prefix probes, and compile-cache maintenance. Release capacity between operations and during waits.
- Show one `smoke prerequisites` row identifying the operation and any blocker. Derive utilization and row state from the same scheduler view.

### Non-goals

Leave standalone `smoke`, session teardown, gate outcomes, package totals, compression limits and CLI options unchanged.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `cli-concurrency` governs admission and release for shared smoke setup during update.
- `cli-activity` identifies active and queued prerequisites alongside package work.

## Impact

Update scheduling, smoke session integration, snapshot and cache helpers, progress rendering, regression tests and README guidance change together. Busy updates may queue setup or package work longer to respect the configured limit. No new dependencies or configuration are needed.
