# Proposal

## Why

The disk-admission regression tests pass a hand-built prerequisite graph to Apply. A Waves regression can catch failures in the graph that Spine derives from package classification during a node-gyp bootstrap.

## What Changes

- Add a regression fixture in `test/Test/Waves.hs` with ample-space, stalled, and cleanup-and-recovery cases.
- Verify that a stalled bootstrap reports the blocked chain, settles the affected packages, and allows independent work to complete.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

None. The existing `disk-space-preflight` requirements cover the behavior under test.

## Impact

The implementation is scoped to `test/Test/Waves.hs` and uses the existing Waves test harness.

## Non-goals

Product behavior changes, new production test seams, and changes to the static-analysis baselines are outside scope.
