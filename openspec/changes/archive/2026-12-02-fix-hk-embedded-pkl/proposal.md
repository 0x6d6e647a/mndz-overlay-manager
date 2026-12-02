# Proposal

## Why

The overlay's HK 2.15.0 build omits the embedded Pkl modules because it builds from a tag archive without the generated module files. The manager's hook configuration uses `hk:/Config.pkl`, so the installed package fails before running any quality checks.

## What Changes

- Plan a `dev-util/hk-2.15.0-r1` overlay revision that embeds upstream Pkl modules in every build.
- Make missing embed inputs a build error and add an offline package regression test for both public module entry points.
- Verify the manager's hook configuration against the rebuilt package with an empty cache.
- Add a `dev-util/hk` smoke check that validates both public module entry points offline, so a build that prints its version but lacks the modules fails smoke.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `smoke-checks` gains an `hk` check for offline `hk:/Config.pkl` and `hk:/Builtins.pkl` resolution.
- `git-hooks-quality-gates` gains an explicit offline compatibility requirement for the overlay's HK package, covering both public Pkl module entry points.

## Impact

The package revision, distfile metadata, and package regression test belong to the sibling `mndz-overlay` repository. The manager owns the quality-gate contract, the integration check against its real hook configuration, and the `hk` smoke definition in `src/Smoke/Definitions.hs`.

## Non-goals

- Introducing an embedding USE flag.
- Changing the manager's hook imports, minimum HK version, or gate ordering.
- Changing the manager's Cargo asset machinery or HK release version.
