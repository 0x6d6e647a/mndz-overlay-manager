# Tasks

## 1. Edge model and stall decision (`src/Update/DiskSpace.hs`)

- [x] 1.1 Move wait edges out of `DiskClaim` into two package-keyed maps in `AdmissionState` (edges a package records around its own wait, and prerequisites the scheduler registers), over a node type that is either a package or the shared image. Keep `diskGateWait` and its signature, writing the first map for package nodes without requiring a claim, and clear a package's wait edges in unit cleanup. Verify: `just test DiskSpace` passes with the existing tests unmodified.
- [x] 1.2 Make the runnable decision follow the union of both maps, keep waiting packages not runnable, keep nodes with no edges runnable, and keep claims as the search roots. Add a test where a package that finished its file work and holds no reservation waits at its gate for a waiting package, and verify it fails before this task and passes after it.
- [x] 1.3 Add the registration function that replaces one node's scheduler-registered blockers (empty clears) as an admission edit, so every call bumps the generation. Export only what `Apply.hs` and the tests import. Add unit tests, each bounded so a regression fails instead of hanging: an image waiter stalls when the image's pending gate key is the requester; a withheld consumer's provider stalls as the requester; a delayed bun-bin commit blocked on the image stalls; clearing a blocker wakes a sleeping waiter that is then admitted; a queued unreserved package with no blockers still lets a waiter wait and be admitted after release; an independent package is admitted throughout. Verify with `just test DiskSpace`.
- [x] 1.4 Extend the stall report: list the requester's dependents nearest first by walking the reverse of both maps with a visited set (the image reads "the materialize image"), and follow the retained total with the holders that retain bytes. Add tests for the chain through the image (node-gyp, the image, B, A in that order, with A's retained bytes) and for a direct dependent, and verify the existing substring assertions (`needed by`, `free`, `retained`, `outstanding`, `additional demand`, `device`) still pass.

## 2. Scheduler registration (`src/Update/Apply.hs`)

- [x] 2.1 In `runAdmitPool`, before the workers start and in one admission edit, register each image waiter as blocked on the image, the image as blocked on the gate keys whose file work is pending (none when no gate keys or the files result is already settled), and each withheld consumer as blocked on its provider. Give `signalGateDone` the key so the image's blockers shrink per key. Verify: `just build` succeeds and the existing `just test Apply` tests pass.
- [x] 2.2 Clear and register on every transition: clear all of the image's blockers when the files result is a failure; clear each image waiter when the ensure releases it or `failEnsureWork` fails it; clear consumers when `queueConsumers` releases or cascades them; register bun-bin as blocked on the image when its file work ends and clear it just before its delayed commit runs. Verify with the tests in 2.3, including one that fails if a clear path is missing.
- [x] 2.3 Add a pool-level test in `test/Test/Apply.hs` through `applyOverlayFromPlan` with a `MutateEnsure` that names an image waiter and a gate key. Use an injected probe for free space and a fake gate that captures the callback the pool wires and records A's wait on B, so A's claim holds bytes while it waits. Assert: the stall is reported for the gate key with the chain; the gate key and the image waiters settle as failures; an independent package completes; a control where another unit releases enough space lets the requester yield its slot, wake and complete. Bound every wait with a timeout. Verify with `just test Apply`.

## 3. Specs, docs and gates

- [x] 3.1 Add a `CHANGELOG.md` entry under 0.1.0.0 describing that a space-constrained `update` now reports a disk admission stall when the only work that could release space is withheld by the image, an overlay provider or a delayed commit, instead of waiting indefinitely, and that the report names the chain. Verify the entry reads as operator-facing behavior.
- [x] 3.2 Run `openspec validate disk-admission-blocked-prerequisites --strict` and confirm it passes. Verify that the delta contains no residual change language ("in this change", "as today") and no internal names.
- [x] 3.3 Run `just check` (which runs `hk check`) and confirm it is green, including the release build for stan and weeder and the coverage step, without changing `.stan.toml` or `weeder.toml`. If a new export is flagged, fix the code and do not broaden the weeder roots.

## Workflow follow-up

- Sync the delta into `openspec/specs/disk-space-preflight/spec.md` and archive the change after review. Scrub the merged text for delta residue.
- Move `disk-admission-prerequisite-stall-handoff.typ` into the wiki's `handoffs/done/` directory.
- The Waves-level bootstrap test is a separate follow-up (`disk-admission-waves-bootstrap-test-handoff.typ`) and is not part of this change.
