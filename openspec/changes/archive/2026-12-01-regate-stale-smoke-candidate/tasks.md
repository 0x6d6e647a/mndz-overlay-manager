# Tasks

## 1. Classify a candidate difference

- [x] 1.1 Export a helper from `Update.Git` that returns the paths changed between two trees, reusing `treeChanges`. Verify with real temporary repositories in `Test.Git`: an unrelated package change, a change inside one package directory, and a deletion each report the expected paths.
- [x] 1.2 Compute a unit's observable package set from a smoked tree: its own package plus the transitive overlay-internal providers across every retained non-live ebuild, using the existing `Update.AtomClosure` readers. Verify in `Test.AtomClosure` a direct provider, a transitive provider, a Gentoo-only atom, an unreadable ebuild (falls back to all package directories observable), and a prune unit's retained PVs.
- [x] 1.3 Add the path attribution rule: `<cat>/<pn>/...` and `metadata/md5-cache/<cat>/<pn>-<pv>` map to a package; shared paths and unparseable paths are always observable. Verify with table-driven tests for `eclass/`, `profiles/`, `licenses/`, `metadata/layout.conf`, a root file, an md5-cache entry, and a malformed path.

## 2. Carry the observable set and report staleness

- [x] 2.1 Extend `GatePassedCandidate` (and the prune equivalent) with the observable set, computed once the gate passes. Verify in `Test.Gate` that a passed gate returns the set and that a failed gate does not.
- [x] 2.2 Change `validateLatestCandidate` to return valid, closure-rejected, or stale from the observable-path diff, and add a `CommitStale` outcome plus the matching `checkGatedCandidate` result. A stale result must not restore the worktree. Verify in `Test.GatedPublish`: HEAD moves by an unrelated commit (valid, no rejection), by a resolved provider (stale), by a shared path (stale), and a closure violation on a stale candidate (closure rejection, not stale). Confirm smoke and provider waits stay outside the repository lock.

## 3. Re-gate once, then hold

- [x] 3.1 Add the per-unit one-shot re-gate budget to `Update.Apply.Publish`: re-enter the gate with the original candidate on the first stale result at either check point, and hold on the second. Verify in `Test.GatedPublish` that a stale-before-publish unit re-gates and commits, a stale-after-publish unit re-gates and commits, and a unit stale at both points holds without a third smoke run.
- [x] 3.2 Re-gate a unit with published assets against its release: pass no staged distfiles and no publish tags on the re-gate request. Verify the gate request in a test and, in a gate test, that the fetch shim is not installed for the re-gate.
- [x] 3.3 Keep failed re-gates final: a re-gate that fails a gated run holds as `gate`, with the published flag set when assets were published. Verify held metadata in `Test.GatedPublish` for a failed re-gate before and after publishing.
- [x] 3.4 Show a status on the unit's row while a re-gate runs and name the first changed observable path in the `stale-gate` report. Verify the rendered progress and error text in the existing progress tests.

## 4. Held unit reason and metadata

- [x] 4.1 Add `HeldStaleGate` with the rendered name `stale-gate`, increase the PV and prune metadata schema versions, record both gates' outcomes, and keep the first gate's logs under distinct names. Verify held-entry round trips in the `held-units` tests, including an entry written before this change still reading.
- [x] 4.2 Hold a stale unit through `holdUnitAs`: the overlay paths match `HEAD` afterward, a prune hold uses the package-level identity, and a hold after publishing reports the published assets. Verify in `Test.GatedPublish`, including an incomplete capture leaving the changes in place.

## 5. Docs and specs

- [x] 5.1 Update `README.md` gating and held-unit sections: the observable-path rule, the one re-gate, the `stale-gate` reason, and the removal of the retry message. Remove every mention of "overlay candidate changed after smoke passed; retry the update" and verify with `grep` that none remains in `README.md`, `src/`, and `openspec/specs/` once merged.
- [x] 5.2 Merge the three deltas into the living specs, scrub delta residue wording, and run `openspec validate` for the change and the affected specs.

## 6. Verify the integrated change

- [x] 6.1 Run focused `just coverage <pattern>` for the Git, AtomClosure, Gate, and GatedPublish suites, then `just check` for the full gate.

## Workflow follow-up

- At archive, sync the `update-smoke-gate`, `held-units`, and `update-apply` deltas into the living specs. The MODIFIED scenario headings "A different candidate tree requires a fresh gate" and "The unit may reuse its gate for the identical tree" keep their names so the merge matches them.
- Validate the affected living specs after the merge and run the required quality gate before closing the change.
