# Proposal

## Why

A completed manager DISTDIR copy can count against capacity twice while its package waits for an atom provider. The copy reservation stays outstanding until the gate, but the free-space sample already reflects the bytes the copy wrote. Admission then refuses a provider whose remaining work fits. This was found by static review of `dc324a3` (`schedule-package-steps`) and reproduced with the handoff fixture: free 140, A copies 60 (free becomes 80), A waits on B, B needs 50. The current calculation requires 110 against 80 and reports `disk admission stalled for dev-util/b`. After reconciliation B is admitted.

The same review showed that `ebuild … manifest` also fetches the upstream source distfiles into the manager DISTDIR for every `DepsAndAssets` package, including git-crate tarballs for Cargo packages. Nothing estimates or reserves those bytes, although `manager-distfiles` already requires planned manifest fetches to contribute to estimated need. Because the stale copy reservation happened to over-protect that fetch, fixing the double count without covering it would remove an accidental margin.

## What Changes

- Reconcile the DISTDIR copy reservation as part of seeding, before atom closure can suspend. Reservation, copy, and reconcile form one bracket, so a failed copy, a partial copy, and cancellation all release the reservation. After the copy, admission relies on live free space for the bytes written.
- Track each claim's outstanding demand in three parts: unit-start demand, the DISTDIR copy, and the manifest fetch. Each part is cleared by its own step. The gate's staged step remains the final clear of all three.
- Estimate the upstream distfiles a `DepsAndAssets` unit's manifest run will fetch, at plan time, from the expanded `SRC_URI` in the md5-cache of the newest local PV and sizes from the package Manifest. Assets-repository URLs are excluded. Names already present in the manager DISTDIR contribute zero. Missing inputs fall back to a documented chain and report a gate warning.
- Include that estimate (with the existing 256 MiB margin) in the command-level free-space gate. Reserve it at admission without the margin from unit start, and reconcile it when the manifest run ends, on success or failure.
- Settle the fetch reservation after every `ebuild … manifest` run, including GitMv units, which already reserve their planned fetch at unit start.
- Update `README.md` and `CHANGELOG.md`. The gate can now refuse runs it previously admitted when the manager distfiles device is nearly full.

The command line and configuration are unchanged.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `disk-space-preflight`: reservations reconcile as the DISTDIR copy and the manifest fetch complete, and a reuse reservation persists until its manifest run ends; a new requirement defines the manifest fetch estimate for `DepsAndAssets` units.
- `manager-distfiles`: the manager distfiles feasibility requirement covers `DepsAndAssets` manifest fetches, not only GitMv.

## Non-goals

- The reuse path's reservation stays prospective. Its bytes are written by the manifest run after the atom wait, so nothing reconciles it during the wait. Reconciling on dependency registration is rejected for that reason.
- GitMv units keep their margin-inclusive dist reservation. Only the settle point moves.
- No Portage-based expansion of the rewritten ebuild, and no HTTP size probes.
- No new CLI flags or configuration keys, and no automatic eviction of staging or distfiles.
- Whether a claimant can reach cleanup after a prerequisite stall is a separate handoff.
- The estimate does not predict a changed `Cargo.lock` for the new PV. Live free space after the manifest run corrects any error.

## Impact

- `src/Update/DiskSpace.hs`: claim buckets, `diskCopyDone`, `diskFetchDone`, the narrower staged step, the estimator, `UnitDiskPlan.udpDistFetch`.
- `src/Update/Apply.hs`, `src/Update/Apply/Env.hs`, `src/Update/Apply/Materialize.hs`, `src/Update/Apply/OverlayWrite.hs`, `src/Update/Apply/GitMv.hs`, `src/Update/Spine.hs`: a keyed seed hook, a keyed manifest runner wrapper, and the call sites.
- `src/Update/Apply/Plan.hs`, `src/Update/Preflight.hs`: plan-time fetch estimate for `DepsAndAssets` units.
- `test/Test/DiskSpace.hs`, `test/Test/Support.hs`, `test/Test/GatedPublish.hs`, atom-closure apply tests.
- `README.md`, `CHANGELOG.md`; specs `disk-space-preflight` and `manager-distfiles`.
