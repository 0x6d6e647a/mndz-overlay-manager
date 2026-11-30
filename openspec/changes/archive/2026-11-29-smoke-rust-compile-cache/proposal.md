# Proposal

## Why

Rust is the largest compile cost left in `smoke`: 817 minutes of Rust `build` steps across smoke and update-gate runs from 2026-11-16 to 2026-11-27. ccache and the Go cache don't cover `rustc`. sccache 0.20.0 (2026-11-23) added Rust path normalization, and the overlay now ships `dev-util/sccache-0.20.1`. A spike on `media-gfx/cadcraft` (8 cores, all Portage sandboxes on) measured a version bump at 385 s instead of 501 s (-23% wall, -25% CPU, 92% Rust cache hits), and an exact rebuild at 312 s (-38%). About 35% of recorded Rust build time is exact repeats or version bumps that this reaches. The decisions and measurements are in the operator's wiki handoff `sccache-rust-compile-cache-handoff.typ`.

## What Changes

- The smoke image carries an sccache binary at `/opt/mndz-compile/bin/sccache` and a wrapper script `/opt/mndz-compile/bin/mndz-rustc-wrapper` next to it. A builder stage in the recipe emerges `>=dev-util/sccache-0.20.0` with the overlay's committed `HEAD` (from `git archive`) visible as a repository. Only the binary is copied into the final image: no Portage package entry, no Rust toolchain, and no overlay.
- The image is rebuilt when the `dev-util/sccache` version at overlay `HEAD` changes. The sidecar records that version.
- Rust compiles in smoke runs go through sccache. The cache lives in a new `sccache/` directory inside each package's compile cache, the same way the existing ccache, Go, configure, and Zig caches do. One sccache server runs per compile phase, on a Unix socket in the build's temporary directory.
- Builds normalize paths so a version or revision bump of the package still hits: sccache base directories `${S}` and `${PORTAGE_BUILDDIR}`, plus `rustc` path remapping of both directories. As a result, path strings embedded in smoke-built binaries (panic locations, debug info) show `/build/...` instead of the build directory.
- `RUSTC_WRAPPER` names the wrapper script rather than `sccache`, so C compiled by cc-rs goes through ccache only.
- The package under test `dev-util/sccache` builds without the Rust cache, so a broken sccache in the image cannot fail the smoke run of its own fix.
- A package's compile cache is used by one run at a time, also across separate commands. A run waits on a host lock for that package and logs that it is waiting.
- **Behavior change:** the default `smoke-compile-cache-max-size` rises from `3GiB` to `24GiB`. Cleanup still keeps 2 GiB free on the filesystem holding Docker volumes. Each package's sccache limit is the smaller of 4 GiB and the budget.
- The per-run compile cache log line and the `compile-cache` metrics event add Rust hits, Rust misses, and the counts of compiles sccache cannot cache, grouped by reason.
- `--no-compile-cache` also turns sccache off. `--reset-compile-cache` also removes the package's sccache directory, which follows from the existing per-package removal.

## Non-goals

- Fixing Cargo git-pinned crates (cargo.eclass `GIT_CRATES` path pins), which still miss on every bump because Cargo hashes their absolute path into `-C metadata`. That is a separate change, handed off as `cargo-git-vendor-source-replacement-handoff.typ`.
- Sharing Rust cache entries across packages. Measured at about 2%, and it would remove per-package isolation.
- Sharing entries between plain and tilde lanes that use different Rust versions. sccache cannot do this.
- Caching in image builds or materialize builds (`build-run-cache-sharing-handoff.typ`).
- Changing which ebuilds, PVs, or packages `smoke` and `update` select.
- Test-phase compiles. Smoke does not run `src_test`.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `smoke-compile-cache`: adds Rust compile caching in the package's cache, its path normalization and remap note, the `dev-util/sccache` self-exclusion, one run per package cache at a time, the larger default budget with a per-package sccache limit, sccache in the opt-out, and Rust counts in the per-run report.
- `smoke-image`: the image contents now allow the sccache binary and wrapper outside Portage's package database. A builder stage reads the committed overlay. The sidecar records the sccache version, and a change of that version rebuilds the image.
- `run-metrics`: compile cache statistics recorded per run add Rust hits, Rust misses, and non-cacheable counts by reason.

## Impact

- **Code:** `src/Smoke/Recipe.hs` (multi-stage recipe, generator id bump), `src/Smoke/Image.hs` (overlay context, sccache version in the sidecar and in the rebuild decision), `src/Smoke/CompileCache.hs` (bashrc hook, `sccache/` directory, size limit, stats markers, report parsing, metrics fields), `src/Smoke/Container.hs` (setup lines), `app/Main.hs` and the update gate wiring (overlay path into image ensure, per-package run lock), `src/Config/Types.hs` (default budget).
- **Tests:** recipe rendering, sidecar round trip and rebuild decision, hook rendering, report parsing, budget default, lock behavior.
- **Docs:** README configuration table and smoke compile cache section (new default, Rust caching, remapped paths).
- **Operator host:** after the upgrade, the first `smoke` or gated `update` rebuilds the smoke image once. That build compiles sccache and installs `rust-bin` in the builder stage only. Docker volume use can grow up to the new default budget.
- **Dependency:** `dev-util/sccache` at version 0.20.0 or later must be available at overlay `HEAD` or in the managed Gentoo tree. If neither has it, the image build fails.
