# Design

## Context

The full path in `Update.Apply.Materialize` already seeds manager distfiles and stages all newly built assets, including an optional rusty_v8 harvest. `Update.Apply.OverlayWrite` writes the ebuild, generates and checks the Manifest, and regenerates the package cache before handing off to the gate. `Update.Apply.Publish` runs full-path publication and verification after the gate. Today its publication error is flattened to text and reported as half-applied. The hold code accepts a unit-wide publication boolean and one release tag.

## Goals / Non-Goals

**Goals**

- Preserve the existing success sequence and the gate's per-unit snapshot and staging behavior.
- Reuse the existing held-entry capture and overlay rollback for publication failures.
- Give operators a record of the publication stages observed for each attempted release.

**Non-Goals**

- Remote repair, retry or rollback beyond the existing best-effort cleanup of a release created by the failed attempt.
- Changes to smoke checks, work admission, push targets or pruning.

## Decisions

### Keep one per-unit order

Put the full ordering in `update-smoke-gate`, with references from the shared spine and ecosystem specs. Keep ecosystem-specific rewrite rules in their own specs. Local Manifest verification uses available input bytes before the gate. A full-path unit separately verifies published downloads from the ebuild URLs before signing. A reuse unit gates using the existing release and skips the full-path publication and verification tail. Repeating the complete sequence in each ecosystem would require updating the same contract in multiple places.

### Use the existing hold operation for publication failures

Propagate a structured publication failure to the unit coordinator with the failed stage, tag, and any completed release cycles. Handle failures from sidecar preparation through release upload, including recoverable filesystem exceptions during publication. Preserve the interrupt and halted outcomes. The coordinator invokes the existing capture-before-rollback operation with reason `publish` after leaving the assets critical section. It reports the unit as failed and creates no overlay commit for it. A capture failure leaves the changed overlay paths available for recovery. Keeping the half-applied warning alone would leave the operator to preserve and restore those files manually.

### Record observations for each release cycle

Associate each planned release tag with its asset basenames. Carry the outcomes across the primary and optional secondary cycles. In the failure path, record completed stages, the failed stage, and any later cycles that were unattempted. Surface the outcome of existing cleanup when the release client attempted it. A failed response can leave remote state uncertain, so mark uncertainty where applicable. Observed success, failure, and cleanup are evidence about this attempt. Additional remote lookups would introduce a new network dependency into recovery and could observe changes made by another actor.

Version the held JSON when changing its shape. Keep existing records readable as files and preserve the information recorded for established hold reasons. A crates release that completed before a rusty_v8 upload failure is recorded as completed. The failed release records the upload error and the observed cleanup outcome.

## Risks / Trade-offs

- Partial publication can leave sidecars, an assets commit, an assets push, or a release. The failure detail identifies the stage and tag so the operator can reconcile the assets repository before retry.
- Capture can fail, for example when cache storage is full. Existing capture-first semantics leave the overlay changes in place and name the paths.
- A multi-distfile gate fixture could pass while omitting a later ordering assertion. Record events on both sides of the gate in the Go and Cargo fixtures and exercise failure at the secondary release.

## Migration Plan

New held entries use the updated metadata version. Existing entries remain on disk as written. The README describes the new reason, recovery outcome, and assets effects that can survive.
