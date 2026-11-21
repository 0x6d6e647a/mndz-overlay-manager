# Design

## Context

Mutation-time admission (`Update.DiskSpace`) keeps one claim per package key. A claim holds `dcOutstanding` (per-device bytes still to be written), `dcRetained` (staging kept on disk) and `dcDependencies`. Admission compares a fresh free-space sample with the new request plus every other claim's outstanding bytes (`tryDiskAdmission`). A claim ends only at unit cleanup (`withDiskUnit`).

Today three things set or clear `dcOutstanding`:

- `StartDiskUnit` reserves the plan's temp and dist needs. For `DepsAndAssets` the dist side is `0` (`Plan.hs`, `pveDistNeed = 0`); only GitMv fetch plans carry one (`Preflight.hs`).
- `reserveDistCopy` first calls `diskUnitStaged` (clears all outstanding and re-measures retained staging), then reserves the staged asset bytes on the DISTDIR device.
- `gateUnitStep` calls `diskUnitStaged` again. Until then, the reservation stays outstanding.

Two orderings matter, and both were confirmed by reading the code and by a scratch spike against the dev build:

```
full path   reserve copy -> seed (bytes written) -> [atom wait] -> ebuild manifest -> gate
reuse path  download to temp -> reserve -> [atom wait] -> ebuild manifest (writes) -> gate
```

On the full path the copy has finished before the wait, so the reservation double counts. On the reuse path the reservation covers bytes the manifest run has not written yet, so it must persist through the wait. `finishUnit` reaches `gateUnitStep` immediately after the manifest run, so no suspension separates them.

Separately, the manifest run fetches every upstream distfile in the ebuild's expanded `SRC_URI` into the manager DISTDIR, not only the unit's assets. For the live overlay, 39 ebuilds in 37 packages use the assets repository. 15 carry `${CARGO_CRATE_URIS}`, which the `cargo` eclass expands at source time, so a text parse of the ebuild misses the git-crate tarballs. All 39 have an md5-cache entry, which holds the expanded list. One entry has a USE-conditional group. For example, `wordcraft-0.18.1` fetches at least 29.6 MB (tarball 11.2, two `craft-libs` 8.3 and 6.0, `egui` 4.1) beside its 49 MB crates asset, and the largest single non-asset file is 11.2 MB.

See `proposal.md` for the motivation and `specs/` for the requirements.

## Goals / Non-Goals

**Goals:**

- A finished DISTDIR copy or manifest fetch stops counting as outstanding demand, whether it succeeded, failed or was cancelled.
- One accounting model for unit-start demand, the copy and the fetch, with an explicit settle step for each.
- The command-level gate and mutation-time admission both see the upstream distfiles a `DepsAndAssets` manifest run fetches.

**Non-Goals:**

- Predicting a changed `Cargo.lock` for the new PV, or expanding the rewritten ebuild through Portage.
- Changing GitMv's margin-inclusive dist reservation, other than where it is settled.
- Reconciling on dependency registration (`diskGateWait`).
- Any CLI, configuration or eviction behavior.

## Decisions

1. **Reconcile inside the seed bracket.** `aeSeedDistfiles` takes the `PackageKey`. `Apply.hs` wires it like `aeStageCopy`: reserve the copy, run the production seed, and always finish with the copy settle (`finally`). `Materialize.hs` stops calling a separate reserve on the full path, so no caller can seed without settling. Alternatives: a separate `aeSettleDistCopy` hook (a future seed site could omit it); reconciling inside `diskGateWait` (rejected, see 3).

2. **Three claim buckets with narrow settle steps.** The claim holds `dcStart` (the existing unit-start demand, temp side), `dcCopy` and `dcFetch`, each a per-device map; admission sums them. Steps: `diskStaged` clears `dcStart` and re-measures retained staging (what `reserveDistCopy` called `diskUnitStaged` for); `diskCopyDone` clears `dcCopy`; `diskFetchDone` clears `dcFetch`; the gate's `diskUnitStaged` clears all three and re-measures. `StartDiskUnit` puts the plan's temp side in `dcStart` and its dist side (`udpDistFetch`) in `dcFetch`. Alternatives: one map decremented by the copy's size (breaks if granted and re-measured sizes differ); a map keyed by component (more structure than three buckets need).

3. **The reuse reservation stays prospective.** The reuse path reserves the downloaded assets' bytes into `dcFetch`, because the manifest run writes them. It is never settled during the atom wait. Settling on dependency registration is rejected: with free at 100, A reserving 60 and waiting, and B needing 50, a settled A would admit B and the later manifest write would hit ENOSPC. A test pins this. The reuse reserve hook is renamed to say it reserves a fetch.

4. **Fetch estimate from md5-cache plus Manifest.** For each target PV, take the newest local PV's md5-cache `SRC_URI`; skip assets-repository URLs (the existing release-download marker); take the name after `->` or else the URL's basename; ignore `flag? (` and `)` tokens; map the newest local PV string in a name to the target PV (revisions never appear in file names); look up each old name's size in the Manifest; count a mapped name already present under the manager DISTDIR as zero (`presentDistfileNeed`); scale with the existing distfile-fetch factor. Alternatives: parse the ebuild text (misses eclass-expanded git crates and gives no sizes); expand the rewritten ebuild through Portage (exact, but only at mutation time and slow); the largest single non-asset `DIST` entry (underestimates Cargo packages two to three times; kept as the first fallback).

5. **Plan-time estimate, two figures.** The estimate is computed where the plan already reads the Manifest, in IO because it reads md5-cache and checks DISTDIR. `UnitDiskPlan` gains `udpDistFetch` (scaled sum, no margin). For `DepsAndAssets`, `udpDistNeed = udpDistFetch + 256 MiB` (one margin per unit) feeds the gate; for GitMv, `udpDistFetch = udpDistNeed` so its reservation is unchanged. Per-PV figures collapse to the maximum, as the existing sequential-PV rule says. Fallbacks (decision 4's first fallback, then the distfile fetch floor) add a warning to the plan, and the gate returns it through `DiskGateOk` warnings, which are empty today.

6. **Settle after every manifest run.** `EbuildRunner` takes the `PackageKey`. `Apply.hs` wraps the production runner so every run ends with `diskFetchDone` (`finally`), covering the three `OverlayWrite.hs` runs, the GitMv run, and the post-deletion run in `Materialize.hs`. Settling an empty bucket is harmless. GitMv units therefore release their planned fetch right after the fetch instead of at the gate. Alternative: explicit calls at `DepsAndAssets` call sites only (a future call site could omit it).

7. **Documentation.** `README.md` gets the upstream-fetch input and the new refusal in its free-space section, and `CHANGELOG.md` gets an entry. `project-docs` item 2 already lists "prior Manifest/GitHub asset sizes" and a fixed safety margin as estimate inputs, so no delta there.

8. **One change, one commit, staged internally.** Tasks land the reconcile first (decisions 1–3, which fix the P2 on their own), then the fetch estimate and settle (4–6). Each stage passes `just check`.

## Risks / Trade-offs

- **New refusals at the gate** → The fetch need is added to `DepsAndAssets` units, plus one 256 MiB margin per unit, so a tight DISTDIR device can now refuse a run that passed. README and CHANGELOG say so, and the refusal names the path with the existing hints.
- **Estimation error for the new PV** (changed `Cargo.lock`, new git crates) → The fetch bucket is reconciled against live free space when the manifest run ends, so an underestimate costs headroom only until then.
- **Stale or missing md5-cache** → The fallback chain proceeds with a warning instead of failing the plan.
- **Reservation held through the pack** → The raw figure is megabytes, and the margin appears only in the gate. Tests with the live-overlay sizes check this.
- **Cancellation during settle** → `finally` runs masked, as in `copyWithDiskAdmission`. Settling takes the admission lock and cannot block on a held one for long.
- **Partial files after a failed manifest** → The next sample sees them through live free space; the settle never tries to account for them.
- **Hook type changes** → `aeSeedDistfiles`, `EbuildRunner` and the reuse reserve hook change shape, so `Spine.hs`, `Test/Support.hs`, `Test/GatedPublish.hs` and the runner stubs are edited mechanically.

## Migration Plan

No data or configuration migration. Rollback is a revert of the single commit. The new gate refusals disappear with it.

## Evidence

- A scratch program compiled against the dev build reproduced the stall with the handoff fixture: `disk admission stalled for dev-util/b needed by dev-util/a … free 80 bytes … outstanding 60 bytes … additional demand 50 bytes`. Adding the staged step after the copy admitted B.
- A scratch program showed `copyFile` leaves no entries in the destination when cancelled mid-copy or when the destination is unwritable (tmpfs only; a real mid-copy ENOSPC was not simulated).
- The live-overlay survey above (39 ebuilds, 15 with eclass-expanded crate URIs, 39 of 39 with md5-cache, 1 with a USE group).
