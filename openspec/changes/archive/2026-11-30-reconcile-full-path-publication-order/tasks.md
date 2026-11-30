# Tasks

## 1. Gate order and integrity

- [x] 1.1 Extend the Go event fixture in `test/Test/GatedPublish.hs` and the multi-distfile Cargo fixture in `test/Test/Materialize.hs` to assert Manifest and package cache before the gate, then sidecars, assets commit, push and release, published-download verification, signed overlay commit and push. Verify both Cargo distfiles and tags reach the same gate and both publication cycles finish before verification.
- [x] 1.2 Add a full-path Manifest failure fixture that asserts zero sidecars, assets commits, pushes and releases, and no gate or overlay commit. Confirm the gate-failure fixture captures staged distfiles before rollback, reuse uses the published release with no publish tail, and a published mismatch still yields a `verify` hold before any overlay commit.
- [x] 1.3 Update the pre-gate digest diagnostic in `Update.Apply.OverlayWrite` to identify the local Manifest mismatch and distfile name. Verify a full-path mismatch reports those details before the gate and creates no publication effects.

## 2. Publication failure capture

- [x] 2.1 Extend release and publication outcomes to carry each tag's asset names, completed stages, failed stage, and observed release cleanup outcome or uncertainty. Keep existing cleanup and propagate publication-stage filesystem failures through the same outcome. Verify create, upload and cleanup outcomes with the release-client fixtures, including failure with unconfirmed cleanup.
- [x] 2.2 Apply the existing held capture and rollback to publication failures after the assets critical section, using reason `publish` and versioned release outcomes in the held JSON. Verify assets push failure after a signed assets commit, secondary upload failure after a completed primary release, and capture failure that keeps the unit's overlay paths. Assert no overlay commit or later publication step for the failed unit, and verify existing hold reasons and overlay push failure behavior still pass.
- [x] 2.3 Update README gated publishing and held-unit guidance with the local integrity check, the new hold reason, capture failure behavior, and surviving assets effects. Compare the operator instructions with the new failure-path assertions and held metadata.

## 3. Integration verification

- [x] 3.1 Validate the proposed deltas with `openspec validate reconcile-full-path-publication-order`. Review the merged spec behavior for obsolete order and failure wording, including shared and ecosystem specs.
- [x] 3.2 Run the full `just check` gate from the repository root. Use `just coverage <pattern>` for focused test iterations and mark the tasks complete once their checks pass.

## Workflow follow-up

- Sync the validated deltas into the living specs during closeout. Check the resulting affected specs for stale publication-before-overlay instructions and leave seed-workflow instructions scoped to seeding.
