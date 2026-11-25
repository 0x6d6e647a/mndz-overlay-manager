# Design

## Context

The baseline landed in `8469408`. The Apply tests cover the blocked chain and wakeup after cleanup with an explicit `MutateEnsure`. The existing `testNodeGypImageStages` fixture runs the real Spine and exercises node-gyp bootstrap followed by final image ensure.

## Goals / Non-Goals

- Exercise real classification, gate scheduling, and disk admission with deterministic ordering and a bounded run.
- Limit test doubles to external operations and existing injection points. Fixture-only production exports, dependency fields, and visibility changes are outside scope.

## Decisions

1. Use `newGateScheduler` through `usdWithGate` and read A's updated cache entry with the production `md5CacheDependencies` parser. Seed the dependency in A's ebuild and have the egencache fake reflect it at the new version's cache path. A callback returning B directly would simplify setup and omit coverage of how the declared dependency reaches the scheduler.
2. Try a supported npm package as B first. It can share the Node ceilings and planning fakes in `testNodeGypImageStages`. Make its release unavailable so ordinary classification selects the full path. A Bun fixture could reuse existing Waves helpers and would need a stable bun-bin provider.
3. Reuse the fixture for ample space, stall, and recovery. The Apply recovery case exercises wakeup with explicit graph inputs. The Waves recovery case also verifies that Spine's derived graph leaves a releaser eligible.

## Risks / Trade-offs

- Keep the probe plentiful through both preflight and setup. Create real retained bytes for A under `runRootPath tempRoot runId` and its package key before staging is measured. In the real scheduler, signal an `MVar` from `gcAroundWait` after the dependency wait is registered. Have the node-gyp bootstrap fake wait for that signal before choosing the free-space reading for node-gyp's start request. Provide enough execution slots for A and the bootstrap to overlap.
- In the recovery case, hold a separate active unit with sufficient releasable staging. Keep it active through the insufficient-space check, then let it clean up so node-gyp is retried. Synchronize the probe observation and release explicitly. Validate that the waiter encounters the shortage and yields its execution slot before asserting recovery. Keep blocking synchronization outside the probe's admission lock.
- Use one timeout per run as a failure bound. A passing ample-space run should demonstrate that A's dependency forms and that B starts after final ensure. If the fixture requires a production-only seam, stop and document the missing seam and why the existing harness could not express it.
