# Proposal

## Why

Prune commits can delete ebuilds and regenerate metadata without a smoke gate, including when pruning is the only work. Closure validation protects dependencies but does not establish that the retained package versions install and pass checks in the resulting tree.

## What Changes

- Gate a separate prune unit against its exact candidate tree before signing and pushing it, including prune-only work.
- Smoke all retained non-live versions with host and lane planning, fail when none can run, and wait for dependencies of the tested versions.
- Capture interrupted, halted, or gate-failed prune work under a distinct held-unit identity and restore it safely after capture.
- Prepare gate prerequisites for prune-only work and preserve existing candidate closure, concurrency, and stale-gate safeguards.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `update-smoke-gate`: Define prune gate coverage, scheduling, prerequisites, and candidate identity.
- `held-units`: Represent and recover deletion-only prune units.
- `md5-cache`: Require regenerated prune cache in the gated candidate.
- `runtime-lanes`: Gate the retained package state before committing prune.
- `update-apply`: Define separate prune gate and interruption recovery boundaries.

## Impact

Update apply, gate planning and scheduling, smoke snapshot planning, held metadata and recovery, and their tests are affected. Prunes can require multiple sequential smoke runs and a working smoke environment even when no PV is materialized.

## Non-goals

- Change package target syntax or add PV selection to the CLI.
- Change standalone smoke behavior, asset publication, or the existing closure and stale-candidate policy.
- Change ordinary pre-gate Manifest or cache failure recovery for prune.
