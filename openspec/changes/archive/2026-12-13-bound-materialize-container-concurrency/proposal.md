# Proposal

## Why

A December 12 update with two jobs reached 13 simultaneous package containers. Prepared units released their jobs to queue for compression and kept their containers alive, accumulating 39 container-hours of waiting even though the compressor was often idle.

## What Changes

- Keep a materialization's job through compression in its existing container. Start immediately when eligible, otherwise retain the job and serve compression requests in arrival order.
- Bound concurrent smoke and materialize containers together by the update's resolved jobs. Exclude shared Portage tools and image build infrastructure.
- Show occupied jobs separately from active compression and identify waiting packages. Record contention, live and peak package container counts and memory at wait boundaries when available.
- Accept that another package may start later while a prepared package holds its job.

## Non-goals

No new settings, parallel compressors, changes to archive encoding, package selection, smoke checks, tools reuse or disk admission policy. No continuous resource sampling or promised speedup.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `cli-concurrency` — define the shared container ceiling and compression exception to ordinary job scheduling.
- `hermetic-asset-materialize` — continue directly into serialized FIFO compression in the same session.
- `cli-activity` — account for retained jobs and distinguish waiting from packing.
- `run-metrics` — expose container occupancy and compression wait diagnostics.

## Impact

Update scheduling, Docker session accounting, progress, metrics, regression tests and README examples change. Existing user configuration and command syntax remain valid. No new runtime dependency is expected.
