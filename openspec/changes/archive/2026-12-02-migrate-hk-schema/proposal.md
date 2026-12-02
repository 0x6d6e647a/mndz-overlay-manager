# Proposal

## Why

The quality gate imports the HK 1.50.0 schema even when contributors run a newer HK binary. HK 2.15.0 can load its own schema offline, keeping the schema aligned with the installed runner and preparing for separate work on check-result caching.

## What Changes

- Load the bundled schema in `.config/hk.pkl`.
- **BREAKING** Set HK 2.15.0 as the minimum supported version for contributors and document it in `CONTRIBUTING.md`.
- Verify the existing check, pre-commit, and standalone formatting behavior under the bundled schema.

## Non-goals

- Check-result caching and changes to quality-gate steps.
- Project-managed installation or exact version pinning of HK.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `git-hooks-quality-gates` gains a minimum supported HK version and offline schema resolution.

## Impact

The migration affects `.config/hk.pkl` and the contributor prerequisites in `CONTRIBUTING.md`. Contributors running an older HK must upgrade before using the project hooks.
