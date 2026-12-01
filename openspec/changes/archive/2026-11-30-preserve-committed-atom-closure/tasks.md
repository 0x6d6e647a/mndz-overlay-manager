# Tasks

## 1. Isolate candidate trees and signing

- [x] 1.1 Add immutable candidate capture from a committed parent and the unit's exact additions, replacements, deletions, Manifest, and cache entries. Exercise candidate construction in Test.Git with real temporary repositories, including unrelated staged and unstaged edits and a deleted path.
- [x] 1.2 Sign the validated tree with the existing overlay GPG readiness path, verify its tree and parent, and advance the branch only if its expected parent still matches. Reconcile only unit-owned index entries and push the exact resulting commit through the existing checked target. Verify branch races, signing failure, index preservation, and commit and push order in Git and publication tests.

## 2. Validate committed closure and prepare safe provider changes

- [x] 2.1 Validate all retained non-live candidate ebuilds against candidate providers, using the union of parent and candidate package identities. Report inherited and introduced violations and unreadable or unparseable candidate paths. Cover broken HEAD, a repair candidate, last-provider removal, a newly added provider, and existing USE, group, SLOT, and live rules in Test.AtomClosure.
- [x] 2.2 Make bun-bin equality compare the concrete revision and preserve tilde matching and the existing rules for other packages. Test an exact pin and a tilde pin across a same-PV revision replacement and exercise the bun-bin add-and-keep path.
- [x] 2.3 Drive reverse-dependency keep and GitMv rename-away from committed observations with actual proposed ebuild changes. Verify a local uncommitted edit cannot release a pin, unversioned and alternative atoms can use remaining providers, and disjoint exact pins retain all required extras.
- [x] 2.4 Keep one prune attempt per provider and ensure ordinary planning can admit an eligible prune-only update later. In Test.Materialize, force provider-first and consumer-first ordering, including consumer success, failure, and held outcomes. Assert every signed Git tree and verify later convergence. Document operator-visible pruning and inherited-violation diagnostics in README.md.

## 3. Bind smoke and publication to validated candidates

- [x] 3.1 Build the existing GitMvAndManifest and DepsAndAssets smoke snapshots from the candidate tree and carry its ID with the passed gate. In Test.Gate, check that unrelated worktree and index content is invisible and that the snapshot includes unit additions and deletions.
- [x] 3.2 Enforce the final check at the common serialized commit entry point for regular commits, delayed GitMv after ensure, and direct prune. In Test.GatedPublish, force a changed HEAD after the gate, verify closure is rechecked, and distinguish identical-tree reuse, stale-tree deferral, and closure rejection. Verify that smoke and provider waits stay outside the repository lock.
- [x] 3.3 Restore only the rejected unit's safely owned paths. Verify ebuild, Manifest, and cache rollback without affecting an earlier commit or unrelated staged and unstaged edits. Cover a conflicting edit that prevents restoration and rejection after asset publication. Document stale-gate recovery and published-asset reporting in README.md.

## 4. Verify the integrated change

- [x] 4.1 Run focused `just coverage <pattern>` for affected suites, `openspec validate preserve-committed-atom-closure`, and `just check` for the full gate.

## Workflow follow-up

- At archive, sync all four deltas into the living specs. Check the committed-tree wording and rename the legacy scenario heading “Keep uses planned remaining consumers” after the delta is merged. OpenSpec uses the old heading to match the scenario during merge.
- Validate the affected living specs after the merge and run the required quality gate before closing the change.
