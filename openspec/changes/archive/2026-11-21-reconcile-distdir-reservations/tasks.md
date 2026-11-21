# Tasks

## 1. Claim buckets and settle steps

- [x] 1.1 Split a claim's outstanding demand into unit-start, copy and fetch buckets in `Update.DiskSpace`, summed by admission per device. Put the plan's temp side in the start bucket and its dist side in the fetch bucket. Verify the existing `Test.DiskSpace` cases still pass unchanged.
- [x] 1.2 Add the staged step (clears only the start bucket and re-measures retained staging), `diskCopyDone` and `diskFetchDone`, and keep `diskUnitStaged` as the gate's clear-all. Test each step against the other buckets, including that the staged step keeps the fetch bucket.
- [x] 1.3 Add `Test.DiskSpace` cases for the handoff fixture (free 140, A copies 60, free 80, A waits on B needing 50: refused before the settle, admitted after), the split-device variant with B's demand on the distfiles device, and a request above live free space that still waits or fails under the forward-progress rules.

## 2. Seed bracket and reuse reservation

- [x] 2.1 Give `aeSeedDistfiles` the `PackageKey` and wire it in `Apply.hs` as reserve, seed, then `finally` the copy settle; drop the separate reserve from the full path in `Materialize.hs`. Verify the production seed hook still builds in `Spine.hs`, `Test/Support.hs` and `Test/GatedPublish.hs`.
- [x] 2.2 Make the reuse reserve hook target the fetch bucket and rename it to say so. Test that the reservation survives the atom wait and that a settle on dependency registration would fail the pinning test (free 100, A reserved 60, B needs 50: B waits).
- [x] 2.3 Add an apply-path test with a real admission and an atom wait stubbed at the provider wait: at the wait, B is admitted after A's copy with free lowered. Cover a copy that fails after the first file and a cancelled copy: both release the reservation, files written stay visible through the probe, and the reservation does not outlive unit cleanup.
- [x] 2.4 Run `just check`. Verify it is green before starting group 3. This stage fixes the double count on its own.

## 3. Manifest fetch estimate and gate

- [x] 3.1 Implement the estimator: newest local PV's md5-cache `SRC_URI`, assets-repository URLs dropped, `->` names, USE-group tokens ignored, newest-PV-to-target-PV name mapping, Manifest sizes, present names as zero, scaled with the distfile fetch factor. Test with a Cargo fixture modeled on `wordcraft-0.18.1` (tarball plus git crates plus crates asset), a USE-conditional group, a present name, and several PVs taking the largest.
- [x] 3.2 Implement the fallback chain (largest non-asset `DIST` size, then the distfile fetch floor) with a warning per fallback unit. Test a new package with no Manifest, a listed name with no `DIST` line, and a missing md5-cache entry.
- [x] 3.3 Add `udpDistFetch` to `UnitDiskPlan`, set `udpDistNeed` to the fetch plus one margin for `DepsAndAssets`, set `udpDistFetch = udpDistNeed` for GitMv, and surface fallback warnings through `DiskGateOk`. Test the gate against a low-free-space fixture naming the manager distfiles path, and that admission reserves the figure without the margin.
- [x] 3.4 Update the free-space section of `README.md` for the upstream fetch input and the new refusals, and add the `CHANGELOG.md` entry. Verify the README matches `project-docs` item 2 and the section's remediation text still applies.

## 4. Manifest settle

- [x] 4.1 Give `EbuildRunner` the `PackageKey` and wrap the production runner in `Apply.hs` so every run ends with `diskFetchDone` under `finally`. Update the `OverlayWrite.hs`, `GitMv.hs` and `Materialize.hs` call sites and the runner stubs in `Spine.hs` and the test support. Verify the project builds.
- [x] 4.2 Test that a failed manifest run releases the fetch reservation and a later admission sees the fetched bytes, that a GitMv unit releases its planned fetch right after its manifest run, and that the fetch reservation persists through an atom wait for both a full-path and a reuse unit.
- [x] 4.3 Run `just check` and verify it is green.

## 5. Integration

- [x] 5.1 Compare the estimator's output with the live Manifest sizes for the assets-using packages in the overlay. Verify each estimate is within the expected margin of the sum of the target PV's non-asset `DIST` sizes, and note any package that falls back.
- [x] 5.2 Run `openspec validate reconcile-distdir-reservations --strict`. Merge the deltas into `openspec/specs/` and scrub any residual change-delta wording from the living specs.
- [x] 5.3 Run `just check` on the final tree. Verify the pipeline passes, including coverage and the release build used by stan and weeder.

## Workflow follow-up

- Archive the change after review.
- Verify the archived result.
