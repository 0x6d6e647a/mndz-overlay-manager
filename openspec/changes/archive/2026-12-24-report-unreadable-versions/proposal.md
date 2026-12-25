# Proposal

## Why

`outdated` offers mise 2026.12.16 although 2026.12.17 is released and would build. The newer version adds a `[target]` table whose condition the manager cannot evaluate, `cfg(all(target_env = "musl", target_pointer_width = "64"))`. The table holds only `mimalloc` from crates.io, which cannot affect the Rust version the manager computes, but the whole version is dropped. Nothing says so.

Four earlier changes each taught the manager one more condition. The next unknown one would again hide versions without a message. Go, Sbcl, Uv and Pdm drop a version just as silently when its runtime requirement cannot be read. Npm and Bun fail the whole package instead, so one bad release blocks good updates.

## What Changes

- A Cargo target table whose condition cannot be evaluated matters only when it holds an enabled crate from the same repository. Tables with only crates.io or git dependencies no longer make a version unreadable.
- In all seven `DepsAndAssets` ecosystems, planning skips a newer version whose runtime requirement cannot be read and goes on to older ones. For Npm and Bun this replaces failing the package.
- `outdated` and `update` log one warning per package for such versions. It names the newest one, the reason, and how many more there are. With `-v`, each of the others is listed too. The exit status does not change.
- When the unreadable version is already in the overlay, the package fails and nothing is changed. Until now `update` could remove the ebuild.
- The check cache keeps the skipped versions, so a cached run repeats the warning. Run metrics record each one.
- `README.md` explains the warning, the failure, and the metrics event.

Example, for a package where the problem remains:

```text
dev-util/codex: skipped 0.180.0 and 26 more: cannot evaluate cfg(target_vendor = "unknown") in tui/Cargo.toml
```

## Non-goals

- Evaluating more `cfg` conditions, or deciding "false and unknown" as false. No target table read in the last full run needs it.
- Failed downloads, malformed files, and a missing `uv.lock` or `pdm.lock`. They still fail the package.
- `rebuild`. An unreadable version fails by itself there, with its current message.
- Requirements read while a version is being built. Those still fail that version.
- New command-line options or config keys. Package targets work as before, and PVs are still selected by planning.

## Capabilities

### New Capabilities

### Modified Capabilities

- `runtime-lanes`: how planning treats a version whose runtime requirement cannot be read, for new and overlay versions, and how it is reported.
- `cargo-crates-assets`: when a target condition that cannot be evaluated makes a Cargo version incomplete.
- `go-tree-lanes`: a missing or unparseable `go.mod` of an overlay version fails the plan.
- `sbcl-deps-assets`: the same for `sbcl.version`.
- `npm-deps-assets`: an unparseable `engines.node` of a newer version skips that version instead of failing the package.
- `bun-deps-assets`: the same for the Bun requirement, and a missing `package.json` counts as unreadable.
- `check-cache`: deps entries keep the unreadable versions.
- `run-metrics`: the `unreadable_version` event and its counter.
- `project-docs`: the README explains unreadable versions.

## Impact

- Cargo floor walk: `src/Update/Cargo/Msrv.hs`. The source harvest during `update` uses the same walk (`src/Update/Cargo/Crates.hs`).
- Planning: `src/Update/Deps/Plan.hs`, `src/Update/Go/Plan.hs`, `src/Update/Go/Lanes.hs`, `src/Update/Go/ModFetch.hs`, `src/Update/Uv/Python.hs`, `src/Update/Npm/Cache.hs`, `src/Update/Bun/Cache.hs`, and a new `src/Update/Requirement.hs`.
- Callers and reporting: `src/Update/Check.hs`, `src/Update/Apply/Plan.hs`, `src/Update/Apply/Materialize.hs`, `src/Update/Apply/Rebuild.hs`, `src/Update/TagReport.hs` (renamed to `src/Update/PlanReport.hs`), `src/Update/Spine.hs`, `app/Main.hs`.
- Check cache: `src/Update/CheckCache.hs`. Existing deps entries are planned once more; the file's schema version stays 1.
- `README.md`, `mndz-overlay-manager.cabal`, and tests under `test/`.
- No new dependency.
