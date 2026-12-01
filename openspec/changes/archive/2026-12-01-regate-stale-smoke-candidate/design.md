# Design: re-gate a unit whose smoked candidate went stale

## Context

See `proposal.md` for the failure. Today `validateLatestCandidate` (`src/Update/Apply/Commit.hs`) rebases the gated `OverlayCandidate` onto the current HEAD and rejects the unit when `ocTree` differs. `ocTree` is the whole repository tree, so the comparison fires for any commit anywhere. The check runs in two places: `checkGatedCandidate`, before a unit that must publish assets publishes them, and `commitAndPushOverlay`, under the overlay lock before signing. Both end in `restoreRejected` and an `ApplyHardFail` with no held entry.

What already helps:

- `ghGate` refreshes the candidate onto HEAD every time it is entered (`Update.Gate`, `grRefreshCandidate`), so a second call starts from the latest tree.
- The held-unit machinery (`holdUnitAs`, `HeldReason`) already captures a patch, staged distfiles, logs, and a metadata file, and records whether assets were published.
- `Update.AtomClosure` already reads every retained ebuild of a tree and parses overlay-internal atoms. The closure spec forbids a second per-package edge map, so the observable-path set must derive from that parsing.
- Reuse-path units already gate against published releases, so a gate that fetches an already-published release exists.

## Goals / Non-Goals

**Goals:**

- A concurrent commit that touches only packages a gate could not observe never costs a smoke run.
- A genuinely stale unit recovers without an operator re-running `update`.
- The new classification fails closed: any path it cannot attribute to an unrelated package counts as observable.

**Non-Goals:**

- No change to closure validation, commit order, push, or slot scheduling.
- No operator-facing budget setting.
- No attempt to prove that a skipped re-gate would pass. Observable-path equality is the contract.

## Decisions

### 1. Staleness is a path-set check on the diff between two candidate trees

`rebaseOverlayCandidate` already produces the rebased tree. Staleness is `treeChanges smokedTree rebasedTree` intersected with the unit's observable set. Both trees contain the unit's own changes identically, so the diff is exactly what other commits changed between the two parents. `treeChanges` is currently private to `Update.Git`; export a function that returns the changed paths between two trees.

Alternative: compare the parents' diff (`ocParent smoked` to the new HEAD). That would include paths the unit itself also changed, which rebase already rejects as overlapping, but it is a different quantity from the tree the gate saw. Comparing candidate trees keeps one definition of "what smoke saw".

### 2. The observable set is computed from the smoked tree

After a gate passes, the unit's observable package set is the unit's own package plus the transitive overlay-internal providers reachable through every retained non-live ebuild of the smoked tree, found with the existing `AtomClosure` readers. Using every retained ebuild rather than only the gated PV over-approximates, which is the safe side.

Path attribution:

- `<cat>/<pn>/...` and `metadata/md5-cache/<cat>/<pn>-<pv>` map to package key `<cat>/<pn>`. A path in the set is observable.
- Any path outside `<cat>/<pn>/` and the per-package cache (`eclass/`, `profiles/`, `licenses/`, `metadata/` other than the cache, `scripts/`, root files) is shared and always observable.
- Anything that does not parse as one of the two package shapes is observable.
- If the closure readers fail on the smoked tree, every package directory counts as observable and the unit is stale on any change.

`GatePassedCandidate` carries the set (a `Set PackageKey`) next to the smoked candidate, so the comparison does not re-read the old tree. The prune gate computes the set from its retained PVs the same way.

Alternative considered: read `md5CacheDependencies` for direct dependencies only. That misses transitive providers the gate emerged, which the second decision of the drill (Q2) excludes.

### 3. The check returns a classified result instead of throwing

`validateLatestCandidate` returns one of: valid candidate, closure-rejected, stale. A new `CommitStale` outcome from `commitAndPushOverlay`, and a corresponding result from `checkGatedCandidate`, lets `publishAndCommit` choose between re-gate and hold. Closure rejection keeps its `CommitRejected` path and `restoreRejected`. A stale result never restores the worktree on its own: the unit's changes stay in place for the re-gate or for the hold's capture.

### 4. One re-gate budget per unit, shared by both checks

`publishAndCommit` holds a per-unit one-shot flag. On the first stale result it re-enters the gate path with the same `UnitCtx` and original candidate, then continues the same publish-and-commit sequence. On the second stale result at either check point, it holds with `HeldStaleGate`.

For a unit whose assets are already published (`published` or `utPublishedBefore`), the re-gate request has no staged distfiles and no publish tags, so Portage fetches from the release exactly as for reuse-path units. Assets were verified at publish time, so the release is fetchable.

The re-gate runs outside the overlay lock and re-enters the normal dependency and execution-slot waits through `ghGate`. Alternatives:

- Re-gate holding the slot or jumping the queue: it saves a wait but breaks the "waiting unit does not hold a slot" rule.
- A separate budget per check point: up to two extra smokes per unit under heavy concurrency, and two rules to specify.

### 5. A new hold reason, `stale-gate`

`HeldReason` gains `HeldStaleGate`, rendered `stale-gate`. Metadata schema versions increase by one for each identity (PV and prune) because a reader of the older version would not know the reason. The metadata records both gates' outcomes. The first gate's logs are kept alongside the second's under distinct names so the entry shows what changed between runs.

A re-gate that fails a gated run is held as `gate`, with `published` true when assets were already published, following the existing gate-failure path. It is not a stale hold.

### 6. Progress and reporting

The unit's row shows a status such as `smoke testing again: candidate changed` while a re-gate runs. The final report for a `stale-gate` hold names the held entry, the reason, and the first changed observable path, so the operator can see why. The wording of the removed error is gone from the code and docs.

## Risks / Trade-offs

- [The observable set under-approximates and an unseen change slips into a signed commit] → Fail closed: unattributable paths and any closure-read failure count as observable, the set covers every retained ebuild of every reached package, and closure validation still runs on the latest candidate.
- [A re-gate after publishing fails, leaving published assets for a unit that never commits] → Same state as any gate failure after publish, reported through the held entry's published flag and the release outcomes already recorded.
- [High concurrency still produces repeated stale units] → Bounded by the one-shot budget. The hold gives the operator a captured unit without redoing mutation or distfile builds.
- [Extra smoke runs raise disk and slot pressure] → The re-gate goes through the same slot and disk admission as a first gate. It cannot run concurrently with itself for the same unit.
- [Schema version bump] → Readers accept the earlier versions. Entries are not rewritten.

## Migration Plan

No data migration. Existing held entries stay readable. The change ships behind no flag: the error text and the first stale outcome change in the next run.

## Open Questions

- Whether a held `stale-gate` entry should record which provider commit invalidated it (a commit id) in addition to the first changed path. It does not change the specs, so it can be settled during implementation.
