# Proposal

## Why

The living specs describe incompatible orders for full-path asset publication and overlay preparation. The running pipeline gates the prepared unit before publishing, but an assets publication failure can leave the overlay dirty and the operator without a complete record of the attempted publication.

## What Changes

- Make `update-smoke-gate` authoritative for per-unit order. Full-path units build and seed distfiles, prepare the ebuild, Manifest and package cache, gate with staged files, publish and verify downloads, then sign and push the overlay commit.
- Hold units after post-gate assets publication failures. Capture the unit and record the observed outcome for each planned release before restoring overlay paths.
- Distinguish pre-gate Manifest integrity from verification of published downloads. Clarify the pre-gate diagnostic and document publication failure recovery in the README.
- Extend Go and multi-distfile Cargo regression coverage.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `update-smoke-gate` owns the per-unit order and distinguishes full, reuse, and GitMv paths.
- `deps-assets` aligns full and reuse materialization with that order.
- `go-vendor-assets` preserves Go-specific rewrite and revision rules while aligning integrity checks and failure reporting.
- `hermetic-asset-materialize` aligns the container and host responsibilities with gate-before-publish.
- `assets-publish` describes stopped publication after overlay preparation and the surviving assets effects.
- `held-units` defines the publication failure hold and its release outcomes.
- `update-command` distinguishes local Manifest integrity, assets publication, and published-download verification failures.
- `update-apply` aligns the atom-closure overlap language with publication after overlay preparation.

- `overlay-atom-closure` clarifies which consumer work can run while waiting for a provider.

## Impact

The apply pipeline, release client, held-entry JSON, event-order tests, and operator README are affected. No CLI or configuration changes are required.

## Non-Goals

- Automatic resume or repair of assets branches and remote releases.
- Changes to release admission, current-attempt upload cleanup, or overlay push targeting.
- Changes to commit-tree atom closure, prune gating, or seed-package workflows.
