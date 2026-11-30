# Tasks

## 1. Image: builder stage and sccache binary

- [x] 1.1 In `src/Smoke/Recipe.hs`, render the three-stage recipe from design D1: `base` (current content), `sccache` (gentoo and `mndz` binds, the smoke-only cache mounts, repos.conf, `~<arch>` keyword and `package.license` for `dev-util/sccache`, `emerge --oneshot ">=dev-util/sccache-0.20.0"`, copy to `/out/sccache`), and the final stage (`COPY` to `/opt/mndz-compile/bin/sccache`, the `mndz-rustc-wrapper` script, a `--version` check). Bump `smokeGeneratorId` to `mndz-overlay-manager-smoke-4`. Verify with recipe rendering tests: three stages; only the builder `RUN` binds `mndz`; no cache mount id shared with the materialize recipe; no `FEATURES` sandbox removal.
- [x] 1.2 Add the overlay path to `SmokeImageConfig`. Before each build, recreate `<smoke cache>/overlay-context/` from `git -C <overlay> archive HEAD` and pass `--build-context mndz=<dir>`. Wire the path in `app/Main.hs` and the update gate setup. Verify with a `test/Test/SmokeImage.hs` test using a fake runner: the `docker build` argv carries `--build-context mndz=…`, and an uncommitted worktree edit is absent from the extracted context.
- [x] 1.3 Read the highest `dev-util/sccache` PVR at overlay `HEAD` (`git ls-tree`, existing ebuild version ordering). Add `sccache_overlay_version` (nullable) to the sidecar and bump its schema version. Rebuild when the value differs. Verify with `test/Test/SmokeImage.hs` cases: sidecar round trip; rebuild on a version change; no rebuild when only `HEAD` moved; an old sidecar without the field rebuilds; no ebuild at `HEAD` is recorded as null.
- [x] 1.4 Make a failed `git archive`/`ls-tree` or a failed sccache build stop the command with an error that names sccache, through the existing image failure path. Verify with a fake-runner test where `docker build` fails in the `sccache` stage and the error text names the sccache build.
- [x] 1.5 Update the `smoke-image` part of README (image contents, the sccache binary outside Portage, the rebuild trigger, keeping the overlay package until ::gentoo ships 0.20 or later). Verify the text matches `specs/smoke-image/spec.md`.

## 2. Run hook, directory, size, and budget

- [x] 2.1 In `src/Smoke/CompileCache.hs`, add `sccache` to the prepared per-package directories (root:portage 2775) and `packageSccacheSize = min(4 GiB, budget)`. Render `MNDZ_SCCACHE_SIZE=<MiB>M` into the cache `make.conf` lines. Verify with unit tests in `test/Test/SmokeCompileCache.hs` for the size at budgets below and above 4 GiB, and for the prepare script listing `sccache`.
- [x] 2.2 Add `mndz_sccache_hook` to `portageBashrc`, called from `pre_src_compile` and `pre_src_install`, with the guards and exports from design D4 (wrapper, socket in `${T}`, basedirs `${S}:${PORTAGE_BUILDDIR}`, both remaps in order, size, frame length, `addwrite`), and `post_src_compile`/`post_src_install` stats writers into `/var/tmp/mndz-sccache-stats/`. Add that directory to `cacheSetupLines`. Verify with rendering tests: the remap order, the `dev-util/sccache` and root guards, and no sccache export when `--no-compile-cache` (`CacheOff`) is used.
- [x] 2.3 Change `defaultSmokeCompileCacheMaxSize` in `src/Config/Types.hs` to 24 GiB. Verify with the `test/Test/Config.hs` default case, and keep the invalid-size case.
- [x] 2.4 Update README: the config table and sample (`24GiB`), the smoke compile cache section (Rust caching, the per-package 4 GiB limit, remapped paths in smoke-built binaries, the `dev-util/sccache` self-exclusion), and the compile cache flags paragraph (`--no-compile-cache` also turns off sccache). Verify the text matches `specs/smoke-compile-cache/spec.md`.

## 3. One run per package cache

- [x] 3.1 In `smokeRunIn` (`app/Main.hs`, shared by `smoke` and update gates), hold an exclusive `flock` on `<smoke cache>/compile-cache.d/<category>/<package>.lock` for the container's lifetime when the cache is on. Try first; when the lock is held, log `waiting for the compile cache of <cat/pkg>, in use by another command`, then block. Reuse `Update.FileLock`. Verify with a test that holds the lock from a second handle: the run logs the wait and starts after release, and runs of two different packages do not wait.
- [x] 3.2 Document the waiting behavior in README's smoke compile cache section. Verify it matches the "used by one run at a time" requirement.

## 4. Report and metrics

- [x] 4.1 Extend `reportScript` to print each stats JSON file after a marker line. Extend `CacheReport` and `parseReport` to sum `stats.cache_hits.counts.Rust`, `stats.cache_misses.counts.Rust`, and the `stats.not_cached` map, counting missing or invalid files as zero. Verify with parser tests on fixtures shaped like sccache 0.20.1 `--show-stats --stats-format json` output (a top-level `stats` object with `cache_hits.counts.Rust`, `cache_misses.counts.Rust`, and a flat `not_cached` map such as `"crate-type (bin)": 62`). Cover two phase files summed, one invalid file ignored, and no files giving zero.
- [x] 4.2 Add `rust <hits>/<misses>` to `reportLine`, and `rust_hits`, `rust_misses`, `rust_not_cached` to the `compile-cache` event in `recordCacheReport`. Verify with tests on the log line and the encoded event fields. Update README's metrics or compile cache text if it lists the event fields.

## 5. Specs and integration

- [x] 5.1 Run a real `smoke` of a Cargo package twice on the operator host (for example `smoke hk`, then `smoke hk` again). Verify that the second run's log line shows Rust hits, `image.json` records `sccache_overlay_version`, `/opt/mndz-compile/bin/sccache` exists in the image, `cargo` and `rustc` are absent from the image `PATH`, and a smoke of `dev-util/sccache` reports no Rust hits or misses.
- [x] 5.2 Run `openspec validate smoke-rust-compile-cache --strict` and fix any issue.
- [x] 5.3 Run `just check` (full `hk check` gate: format, lint, release build, stan, weeder, coverage tests) and verify it passes.

## Workflow follow-up

- Archive the change with its deltas synced into `smoke-compile-cache`, `smoke-image`, and `run-metrics` after review.
- Update the wiki handoff `sccache-rust-compile-cache-handoff.typ` status to shipped, with the archive path.
