# Design

## Context

See proposal.md for the observed run. Update.Spine passes an image-only wrapper to productionGateSession in app/Main.hs. Smoke.Run.withSmokeSession creates a snapshot around a continuation that includes probes, cache preparation and the entire gate session. Update.Gate.Session keeps that continuation alive until package work finishes. Standalone smoke uses the same helpers but starts package workers after setup.

## Goals / Non-Goals

**Goals**

Keep each operation visible through the existing scheduler and allow a single job to pass from setup to a gate safely. Preserve the existing setup order and failure handling.

**Non-Goals**

Leave the standalone worker pool, per-unit gate snapshots, cache policy, stale-resource selection and teardown unchanged. Introduce no new scheduling pool or progress counter.

## Decisions

### Schedule at the operation boundary

Generalize the image wrapper into a stage-aware runner supporting different result types. Supply it from Update.Spine through productionGateSession and use direct execution for standalone smoke. Use CLI.Jobs shared work with UnlocksWork priority and a fresh ticket per operation. Replace the existing GateImage registration to avoid double charging. Schedule the two startup sweeps separately, then each image ensure, snapshot creation, each probe and enabled cache maintenance. Treat inspection and cleanup under one exclusive cache lock as one maintenance operation to preserve consistency.

A session-wide grant would prevent the first gate from running with one job. In Smoke.Tree, wrap only createSnapshot inside the existing lifetime management. Release before invoking the continuation and retain exception-safe removal on exit. Release the final setup grant before publishing readiness.

### Separate lock waits from execution

Register the cache stage as waiting without making it eligible for execution while acquiring the file lock. Once locked, queue it for capacity and run the protected work under one grant. Preserve cache fallback and skip disabled work. Keep lock release exception-safe across admission and execution. Wrapping prepareCompileCache externally would charge the lock wait. Keep other lock contenders outside job ownership to avoid cycles.

### Render from shared grants

Carry the operation and wait reason through the ready snapshot. In CLI.Progress map all setup stages to one stable label and render the action alongside the current blocker while waiting. Preserve folding, elapsed time conventions and stop precedence. A separate activity reporter could diverge from the utilization header. Remove each registration on every exit, including cancellation while queued.

## Risks / Trade-offs

- [Less overlap under contention] → Apply existing priority and age rules at every stage boundary. Never reserve the next grant.
- [Leaked grant or snapshot after interruption] → Exercise queued cancellation, setup failure and session close with one slot and bounded test timeouts.
- [Tests bypass production scheduling] → Share the stage integration with gate fixtures, including the image-only fixture in Test.Waves.

## Migration Plan

Ship the scheduler and renderer together with README guidance. No persisted data changes. Reverting the integration restores image-only accounting.
