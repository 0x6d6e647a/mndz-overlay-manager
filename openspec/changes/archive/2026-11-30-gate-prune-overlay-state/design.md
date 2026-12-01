# Design

## Context

`materializeDepsPlan` currently calls `pruneExtras`, regenerates package cache, and commits with no gated candidate. `GateRequest` and `UnitCtx` carry a single PV, and in-flight registration starts at the gate. Candidate capture, closure validation, stale-tree deferral, gate scheduling, and held capture already exist for PV units. See the proposal for the failure being addressed.

## Goals / Non-Goals

**Goals:**

- Extend the established gate and recovery pipeline to a deletion-only package unit without inventing a PV.
- Preserve candidate identity across dependency waits, smoke runs, and signing, including concurrent HEAD changes.
- Cover prune-only work and interruptions throughout mutation.

**Non-Goals:**

- Replace the closure, smoke, or publishing machinery, or change standalone smoke semantics.
- Fold pruning into a PV unit or change ordinary pre-gate preparation failure policy.

## Decisions

1. **Separate prune identity and pipeline.** Represent unit identity explicitly as PV or prune in gate, in-flight, and hold data; retain the existing PV behavior and paths. Prune uses a no-publication tail and its own commit after all PV units succeed. Folding into the last PV would need a second path for prune-only updates and would alter failure isolation.
2. **Candidate-based retained smoke plan.** Build the candidate from the committed parent and exact prune paths after Manifest and egencache, and derive retained non-live PVs, keywords, floors, lane assignments, and dependency union from its snapshot rather than the mutable worktree. Reuse standalone smoke planning, reporting, and sequential per-package execution. Keyword skips are reported; require at least one runnable PV and fail on any planned failure. Representative-only testing was rejected because it misses exact-pin keeps. Multiple PVs and distinct ceilings can multiply build time.
3. **Use the scheduler and candidate safeguards.** Wait on the union of selected in-progress dependencies without a package slot, refresh and validate the candidate after waits, and rederive the run plan from the refreshed tree. Run all smoke checks against that one tree without the overlay lock. Before signing, recheck closure against latest HEAD and defer if the validated tree differs; reuse the gate only for an identical tree. No automatic gate retry is introduced. A refresh must not silently use dependency information inconsistent with the final candidate; re-evaluate waits when the refreshed retained dependency set changes.
4. **Track recovery before mutation.** Register prune before its first deletion with enough dynamically updated path and log information to capture interruption or halt during preparation and gating. Capture a deletion patch and available logs before safe rollback. Keep existing rejection restoration rules, preserve changes on capture failure or unsafe restoration, and leave ordinary Manifest/egencache failures under the existing half-applied policy. Unregister a completed commit before interruption cleanup can treat it as uncommitted.
5. **Versioned prune hold.** Use `<category>/<pn>/prune/` under the existing run hold root, separate from PV paths, recording unit kind, base, deleted paths, retained runs, and empty publication data. Preserve interpretation of existing PV entries, avoid collisions, and make any metadata schema version change explicit. Picking a retained PV as the identifier would be misleading.
6. **Prune counts as work.** Ensure smoke preflight, image, snapshot, and probe readiness can be initialized for prune-only work before mutation. Keep the no-work fast path and existing prerequisite failure behavior. Retain the existing package execution and progress mechanisms.

## Risks / Trade-offs

- **Expensive gates** → Run per-package versions and ceilings sequentially as smoke does; document the additional cost and do not hide skipped or failed runs.
- **Concurrent candidate changes** → Gate only a refreshed closure-valid tree and enforce the existing identical-tree rule at signing; test actual Git trees and unrelated staged work.
- **Partial interruption capture** → Update tracked paths as mutations occur; test interruption during deletion, Manifest, cache, and gating, plus failed capture and unsafe rollback.
- **Held metadata compatibility** → Preserve existing PV entries and test prune and PV identities in the same run.

## Migration Plan

No data migration is required for existing holds; readers must continue to understand their existing schema. Deploy with the updated program and specifications together. Roll back the program if necessary; existing held entries remain inspection artifacts and must not be deleted.
