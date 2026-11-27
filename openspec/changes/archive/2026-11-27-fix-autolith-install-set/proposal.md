# Proposal

## Why

Autolith updates to 0.67.57 and 0.70.0 failed the installed version check after a successful build. The package omitted runtime files and the recovery image could not clone its root-owned source repository as the smoke user.

## What Changes

- Publish the overlay repair as `dev-util/autolith-0.67.47-r1`. Install required runtime files, build both cores against the packaged Git provenance, and reject incomplete staged installs.
- Allow non-root recovery clones with two package-specific Git trust entries and ship offline re-emerge guidance for stale images.
- Replace the ineffective start smoke with positive installed checks, including forced pristine recovery and the relocated helper path. Keep the existing update publish gate.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `dev-util-autolith-seed` covers the staged runtime payload, packaged provenance, wrapper, recovery and operator acceptance.
- `smoke-checks` defines positive Autolith checks against the installed package.
- `update-apply` adds coverage for carrying the repaired template through an upstream PV bump.

## Impact

The overlay ships the ebuild revision and package-owned runtime files through its own metadata and signed commit flow. The manager updates `autolithDef` and its specs. `smoke autolith` and `update autolith` remain package-target commands. Candidate versions follow the existing DepsAndAssets Sbcl lane selection.

## Non-goals

P7 spec archaeology, P8 latent packaging issues, the broader seed audit including Ralph-tui, upstream installation-kind support, general relocatable-image work, and changes to telemetry defaults or update gating are follow-ups or outside this repair.
