# Proposal: re-gate a unit whose smoked candidate went stale

## Why

`update` rejects a unit with `overlay candidate changed after smoke passed; retry the update` whenever HEAD advances between the unit's smoke gate and its signing and the rebased candidate tree differs from the smoked one. The comparison is on the whole repository tree, so any commit anywhere in the overlay triggers it, including a sibling unit that touched an unrelated package. With concurrent package slots the window is the length of a smoke run, so units that finish together reject each other. On 2026-11-30 `dev-util/grok-bot-bin`, `grok-build-bin`, `kiro-cli-bin`, and `kiro-ide-bin` all failed this way.

The rejection is a hard fail with no held entry. The smoke result, logs, and staged distfiles are discarded, and "retry the update" repeats planning, mutation, and a full smoke run for work that already passed.

## What Changes

- The stale-gate comparison counts only paths a smoked unit could observe: its own package directories and md5-cache entries, every overlay-internal provider its gate resolved (transitively), and shared non-package paths (`eclass/`, `profiles/`, `licenses/`, `metadata/` outside per-package cache, root files). A concurrent commit that changes only other packages' directories no longer invalidates a passed gate.
- A unit whose relevant paths did change is re-gated once, automatically, against the latest candidate. The same re-gate budget covers the check before assets publish and the check before signing, including after the unit's assets are published (the re-gate fetches the published release).
- A unit that is stale again after its re-gate is held, not hard-failed. The held entry has the new reason `stale-gate`, captures the unit's patch, staged distfiles, and logs, and rolls the overlay paths back to `HEAD`.
- Closure validation of the latest candidate still runs before every signing and is unchanged.
- **BREAKING (operator-visible):** `update` now runs a second smoke gate for a unit without being re-invoked, and the unit-level error `overlay candidate changed after smoke passed; retry the update` is replaced by the held entry's report. The `update-smoke-gate` rule "deferred without … automatically rerunning smoke" is removed.
- The `held.json` schema version increases to admit the new reason.

## Non-goals

- Gate failures stay final: a gated run that fails is not retried. Only a gate that passed and then went stale is re-run.
- No change to closure validation, to commit ordering, or to the push path.
- No CLI flag or config key for the re-gate budget. It is one per unit.
- No serialization of signing behind smoke, and no change to slot scheduling beyond the re-gate re-entering the normal wait for an execution slot.
- No `resume` command. A `stale-gate` entry is kept like every other held entry, and a later `resume` must re-gate it rather than trust the old pass.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `update-smoke-gate`: the stale-gate requirement narrows the comparison to the unit's observable paths, a stale unit is re-gated once automatically, and the prune gate follows the same rule.
- `held-units`: adds the `stale-gate` hold reason, its metadata, and its report.
- `update-apply`: candidate rejection no longer hard-fails a stale smoke gate. Stale gates follow the re-gate and hold rules, and published assets are reported when a stale unit is held after publishing.

## Impact

- `src/Update/Apply/Commit.hs`: `validateLatestCandidate` and `checkGatedCandidate` classify a tree difference as relevant or irrelevant instead of comparing `ocTree` for equality.
- `src/Update/Apply/Publish.hs`: re-gate loop and budget around `gateUnitStep` / `publishAndCommit`, and the new hold outcome.
- `src/Update/Gate.hs`, `src/Update/Gate/Session.hs`: the gate result carries the unit's resolved provider set so the observable-path set can be computed after the run.
- `src/Update/Held.hs`: `HeldReason`, its rendering, and `held.json` versioning.
- `src/Update/Git.hs`: a helper that lists paths that differ between two trees (`treeChanges` already exists internally).
- Tests: `test/Test/Gate.hs`, `test/Test/GatedPublish.hs`, and held-entry tests.
- Docs: README sections on gating and held units, per `project-docs`.
