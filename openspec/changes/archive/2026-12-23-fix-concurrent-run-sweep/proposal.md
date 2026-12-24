# Proposal

## Why

On 2026-12-22 a `smoke` command started from a copied binary deleted the running containers and the tree snapshot of a live `update`. Its startup sweep only recognises an owner whose executable path equals its own. The deletion failed three healthy packages, one of which had not started a container, and every error blamed container cleanup or `dependencies` instead of the real cause.

## What Changes

- Every product container and tree snapshot records its owner's process start time next to its process id. A sweep treats the owner as alive when both match, whatever the path of its executable.
- Items without a recorded start time, left by older builds, are kept while their process id exists.
- A sweep logs one warning for each container or snapshot it removes, and records each removed, kept or failed item in run metrics.
- When Docker reports an error removing a package container, the program waits up to 60 seconds for the container to disappear before treating the removal as failed. Only an unconfirmed removal stops `update` from starting more package containers.
- A cleanup problem no longer replaces the result of the run it follows. A pass stays a pass, and a real failure keeps its own text.
- Smoke runs that fail because of their container (create, start, setup script, stopped mid-run, or not started because of an earlier unconfirmed removal) report the new stage `container`. The message names the step that was running.
- Units held for such a failure record the new reason `container`. `held.json` moves to version 5 for PV units and 6 for prune units. **BREAKING** for scripts that assume `gate` covers these holds, or that check for the old versions.

### Non-goals

- Limiting how many commands may run at once, or warning that another one is active.
- Retrying a run whose container stopped. The unit is held and other units continue.
- Protecting new containers from binaries built before this fix. Those must be rebuilt or deleted.
- Sweeping images or volumes other than tree snapshots, and changes to image pruning.
- Changing which stage or hold reason applies to unready gate prerequisites (images, snapshot, sandbox probe).

## Capabilities

### New Capabilities

- `leftover-sweep`: how the containers and tree snapshots of dead commands are recognised, removed and reported without touching those of live commands.

### Modified Capabilities

- `hermetic-asset-materialize`: the sweep of leftover sessions follows `leftover-sweep` instead of its own liveness rule.
- `cli-concurrency`: removal of a package container is confirmed before capacity is reused, and an unconfirmed removal blocks new package containers without changing finished results.
- `smoke-command`: result lines gain the `container` stage, with rules for when it applies.
- `smoke-environment`: a dependencies failure caused by the container is not reported as `dependencies`.
- `update-smoke-gate`: a run whose container stopped is not retried.
- `held-units`: metadata gains the reason `container`.
- `run-metrics`: a `sweep` event is added; `schema` stays 3.
- `project-docs`: the README covers overlapping commands, leftover cleanup and container failures.

## Impact

- Code: `src/Update/Process/Docker.hs`, `src/Update/Process.hs`, `src/Update/Shutdown.hs`, `src/Smoke/Tree.hs`, `src/Smoke/Container.hs`, `src/Smoke/CompileCache.hs`, `src/Update/Gate/Session.hs`, `src/Update/Held.hs`, `src/Update/Apply/Publish.hs`, `src/Update/Spine.hs`, `app/Main.hs`, and one new module for process ownership.
- Docker: one more label on product containers and tree snapshots. Existing images and volumes are unaffected.
- Output: new `fail: container` result lines and removal warnings. Exit statuses are unchanged, except that a unit whose last run passed no longer fails because of cleanup.
- No new dependencies, flags or config keys.
