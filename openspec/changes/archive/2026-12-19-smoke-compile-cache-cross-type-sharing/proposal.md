# Proposal: share Go and Rust compile caches between native and prefix smoke runs

## Why

A package's native and prefix smoke runs compile largely the same Go and Rust results, but each smoke type keeps its own compile cache volume, so the prefix run, which follows the native run, starts cold. Spikes on 2026-12-18 ran prefix smoke runs on caches seeded from native's: `dev-util/usage` reused 146 of 146 Rust compiles (104 s against 383 s cold) and `dev-db/dolt` reused about 86% of its Go results (76 s against 288 s cold), with every lane passing.

## What Changes

- **BREAKING (operator-visible):** one compile cache volume, `mndz-smoke-compile-cache`, serves both smoke types. Each package directory holds `shared/` (Go and Rust results, used by both types), `native/` and `prefix/` (ccache, configure and Zig results of one type) and a root-only `meta/` with cleanup's stamps. The volume's existing contents are discarded once, when a build with the new layout first cleans it, and every package rebuilds its caches. Prefix runs stop using `mndz-smoke-prefix-compile-cache`; removing it stays a manual operator action.
- Prefix runs reach the shared results through an idmapped bind mount made inside the prefix container, so results that native builds write as `portage` appear as the prefix owner's, and the prefix's results are stored as `portage`'s. Native runs mount the shared results directly.
- When an idmapped mount is not possible, prefix runs keep private Go and Rust results under `prefix/` and the command warns once.
- Prefix builds get a marker define in `CPPFLAGS` and `CGO_CPPFLAGS`, so Go results that compile C code never cross types, and prefix `CFLAGS`/`CXXFLAGS` are normalized to the profile's single `-O2 -pipe` (the bootstrap duplicates them).
- One lock per package covers runs of both types. Cleanup's resets and inventory removals take that lock too, so they never delete a cache a running build uses.
- Cleanup, budget accounting, command protection, eviction markers and re-creation counting work per package instead of per package and type. A reset clears the whole package whatever `--type` selects. A single-type command's cleanup may evict a whole package.
- The volume records its layout version; builds refuse layouts they do not know. Older builds must not be used against a converted volume.
- Run metrics label cleanup removals by package only and record whether each run used the shared results.
- README documents the shared layout, the fallback, the layout version and the retired prefix volume.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `smoke-compile-cache`: one volume for both types with shared and per-type parts, the idmapped shared mount and its fallback, the cgo marker, per-package accounting and reset, the lock across types and cleanup, and the layout version.
- `smoke-prefix-environment`: prefix compile caches use the shared volume; prefix builds use the profile's compiler flags.
- `smoke-environment`: `eclean` keeps the one compile cache volume.
- `run-metrics`: cleanup labels without a type prefix; runs record whether they used the shared results.
- `project-docs`: README requirements name the single compile cache volume, its layout and the retired prefix volume.

## Non-goals

- Sharing results between the plain and tilde lanes beyond what one package's cache already shares.
- Sharing ccache, configure or Zig results across types. Zig stays per type; revisit when the overlay has Zig packages.
- Migrating existing cache contents into the new layout.
- Changing the 4 GiB per-package Rust cache limit; mise's hit rate is measured after landing first.
- Changing the shared `::gentoo` binary-package compromise between types.
- Deleting `mndz-smoke-prefix-compile-cache` from the program; it is removed by hand once the new layout is verified.
- Docker's or Podman's own idmapped volume options; the mount is made inside the container.

## Impact

- Code: `src/Smoke/CompileCache.hs` (layout, mounts, locks, inspection and apply scripts, start script, bashrc hooks), `src/Smoke/CompileCache/Plan.hs` (per-package entries), `src/Smoke/Container.hs` (run mounts, root setup, prefix `make.conf` fragment), `app/Main.hs` (preparation, run dispatch) and their tests under `test/Test/`.
- Operators: one cold rebuild of every package's compile cache after upgrading; delete `mndz-smoke-prefix-compile-cache` by hand; do not run older builds against the converted volume.
- Host: idmapped mounts need kernel and filesystem support for the Docker volume directory (Linux 6.18 on btrfs here); elsewhere prefix runs fall back to private Go and Rust results.
- Docs: `README.md` smoke compile cache, prefix smoke type and run metrics sections.
