# Design

## Context

See proposal.md (Why) for motivation and measurements. The relevant code paths today:

- **Image recipe.** `src/Smoke/Recipe.hs` renders a single-stage recipe (generator `mndz-overlay-manager-smoke-3`). One Portage `RUN` binds the managed tree from the `gentoo` build context and uses the smoke-only binhost, distfiles, and binpkgs cache mounts.
- **Image ensure.** `src/Smoke/Image.hs` `ensureSmokeImage` rebuilds the image when it is missing or gone, when the generator differs, or when the stage3 digest moved. The tree commit in `image.json` is informational only. `SmokeImageConfig` has no overlay path today. `app/Main.hs` builds it, and `src/Update/Apply.hs` uses it for update gates.
- **Compile cache.** `src/Smoke/CompileCache.hs` renders `/etc/portage/bashrc`: `pre_src_*` hooks that call `mndz_cache_hook`, which handles Go, Zig, and configure. It also renders the ccache config, the make.conf lines, the setup lines, the per-run `reportScript`/`parseReport`, and the cleanup planner. The prepare helper creates `ccache/ go/ autoconf/ zig/` (root:portage 2775) under `<cat>/<pkg>/`.
- **Runs.** `src/Smoke/Container.hs` `performRun` runs setup, the dependencies step, the build step, extras, and checks, then the report script when the cache is on. `app/Main.hs` `smokeRunIn` wraps one run in its container and records the report.
- **Locking.** `Update.FileLock` provides `withFileLock`. Cleanup holds `<smoke cache>/compile-cache.lock` only while cleanup runs.

A spike on `media-gfx/cadcraft` (wiki `sccache-rust-compile-cache-handoff.typ`) verified the hook below inside the smoke image with all six Portage sandbox features on.

## Goals / Non-Goals

**Goals:**

- One mechanism shared with the existing compile cache: the same volume, per-package subpath, bashrc hooks, cleanup, reset, opt-out, report, and metrics paths.
- Smoke of `dev-util/sccache` itself stays a clean install, and a broken sccache in the image can never stop its own fix from passing the gate.
- The image's sccache always comes from a version that is committed to the overlay (and so has passed its own gate) or is in the managed tree.

**Non-Goals:**

- A Rust cache in materialize or image builds.
- Cross-package or cross-lane sharing.
- Fixing git-pinned crate misses (separate handoff).
- sccache's client-side mode, remote backends, or distributed compilation.

## Decisions

### D1. Multi-stage recipe; only the binary reaches the image

The recipe gets three stages:

```
FROM gentoo/stage3:<tag>@<digest> AS base
  (the current recipe, unchanged)
FROM base AS sccache
  RUN binds gentoo (read-only), mndz (read-only, from the `mndz` build context),
      and the same smoke-only cache mounts;
      writes repos.conf for mndz, package.accept_keywords
      "dev-util/sccache ~<arch>", package.license "dev-util/sccache *";
      emerge --oneshot ">=dev-util/sccache-0.20.0";
      install -D /usr/bin/sccache /out/sccache
FROM base
  COPY --from=sccache /out/sccache /opt/mndz-compile/bin/sccache
  RUN writes /opt/mndz-compile/bin/mndz-rustc-wrapper (exec /opt/mndz-compile/bin/sccache "$@"),
      chmod 0755, and runs `/opt/mndz-compile/bin/sccache --version`
```

The generator id becomes `mndz-overlay-manager-smoke-4`.

- **Why:** sccache's own smoke must test a fresh install. A Portage-installed copy would hide missing `RDEPEND`s, and a run of `emerge dev-util/sccache` would replace the binary that the hook is using. The builder stage's `rust-bin` stays out of the final image, which keeps the "No toolchains" scenario true.
- **Library check:** with the overlay's default `+system-zstd`, the spike's binary needed only `libzstd`, `libgcc_s`, and `libc`, all in stage3. The final `--version` step fails the build if that ever changes.
- **Repository choice:** the floor `>=0.20.0` with no repository pin lets Portage pick the higher of the overlay's and the tree's versions (Q11).
- **Alternatives:** installing it as a Portage package (rejected: upgrade-path smoke, and the gate could block the fix); installing per run (rejected: the lane's Rust mask would apply to the build, and every run would pay for it); the upstream musl release binary (rejected: not emerge-built and not gated).

### D2. The overlay context is `git archive HEAD`

Before each build, `ensureSmokeImage` recreates `<smoke cache>/overlay-context/` from `git -C <overlay> archive HEAD` and passes it as `--build-context mndz=<dir>`. `SmokeImageConfig` gains the overlay path, wired in `app/Main.hs` and the update gate setup.

- **Why:** only committed ebuilds can be the cache tool. During `update`, the worktree can hold unreviewed edits, and the image is ensured before any mutation in any case.
- **Alternatives:** binding the live worktree (rejected: uncommitted edits); `git worktree` (rejected: writes to the overlay's `.git`); a Docker git-URL context (rejected: ignores unpushed commits).

### D3. The sccache version at `HEAD` joins the image identity

`git -C <overlay> ls-tree --name-only HEAD dev-util/sccache/` lists the ebuilds, and the highest PVR comes from the existing ebuild version ordering. That is one cheap git call per ensure. The sidecar gains `sccache_overlay_version` (string or null) and its schema version is bumped. A mismatch with the recorded value, including an older sidecar without the field, triggers a build. No ebuild at `HEAD` is recorded as null; the builder then relies on the tree.

- **Why:** this rebuilds exactly when the gated binary changes, and covers revision bumps.
- **Note:** a newer ::gentoo sccache is adopted at the next rebuild for any reason (a stage3 move, a generator bump, or an overlay version change), because the tree commit stays informational.
- **Alternatives:** the overlay `HEAD` commit (rejected: rebuilds on every overlay commit); a directory hash (rejected: rebuilds on Manifest-only changes).

### D4. Hook: `src_compile` and `src_install` phases, one server per phase

`portageBashrc` gains `mndz_sccache_hook`, called from `pre_src_compile` and `pre_src_install`. It is active only when all of these hold:

- `EUID` is not 0;
- `${CATEGORY}/${PN}` is not `dev-util/sccache`;
- `/opt/mndz-compile/bin/sccache` is executable;
- the package's `sccache/` directory exists.

Otherwise it unsets `RUSTC_WRAPPER`. When active it exports:

```
RUSTC_WRAPPER=/opt/mndz-compile/bin/mndz-rustc-wrapper
SCCACHE_DIR=/var/cache/mndz-compile/sccache
SCCACHE_SERVER_UDS=${T}/sccache-${EBUILD_PHASE}.sock  SCCACHE_IDLE_TIMEOUT=0
SCCACHE_BASEDIRS=${S}:${PORTAGE_BUILDDIR}
SCCACHE_CACHE_SIZE=${MNDZ_SCCACHE_SIZE}  SCCACHE_MAX_FRAME_LENGTH=104857600
RUSTFLAGS="${RUSTFLAGS} --remap-path-prefix=${PORTAGE_BUILDDIR}=/build --remap-path-prefix=${S}=/build/src"
```

It also calls `addwrite` on the cache directory and the stats marker directory.

- **Order:** rustc applies the last matching remap. Putting `${S}` after `${PORTAGE_BUILDDIR}` makes sources map to `/build/src`. The spike checked this in the container.
- **Install phase:** it is hooked because some ebuilds' `cargo_src_install` runs `cargo install`, which can compile. The spike measured only `src_compile`; the install hook costs nothing when no `rustc` runs. `src_test` is not hooked, because smoke does not run tests.
- **Why one server per phase:** `pid-sandbox` kills a server when its phase ends, and `network-sandbox` leaves no loopback, so a Unix socket in `${T}` is the setup that worked. Basedirs are read when the server starts, which per-phase servers make per-package for free.
- **cc-rs:** cc-rs detects sccache by the wrapper's file stem. The `mndz-rustc-wrapper` name keeps C on ccache only (Q7).

### D5. Directory, size, and budget

The prepare helper adds `sccache/` (root:portage 2775) to the per-package directory set. Setup appends `MNDZ_SCCACHE_SIZE=<MiB>M` to `make.conf` from a new `packageSccacheSize budget = min(4 GiB, budget)`, rendered next to ccache's `max_size`. `defaultSmokeCompileCacheMaxSize` becomes 24 GiB.

The existing cleanup handles sccache with no new pass: inventory removal, 30-day idle, and package LRU all work on the whole package directory, and reset deletes it. Entries for an old Rust version age out through sccache's own size-based LRU.

- **Alternatives:** a separate Rust budget key with its own pass (rejected in Q4: two settings and two LRU passes).

### D6. One run per package cache: a blocking host lock

`smokeRunIn` takes an exclusive `flock` on `<smoke cache>/compile-cache.d/<category>/<package>.lock` for the whole container lifetime, only when the cache is on. It first tries without blocking. If the lock is held, it logs `waiting for the compile cache of <cat/pkg>, in use by another command` and then blocks.

- **Why:** upstream warns that concurrent servers on one local cache "will race and cause spurious build failures", and a spurious failure would hard-fail an `update` gate (Q6). ccache and the Go cache are safe, but the lock covers the whole package cache so the rule stays simple.
- **No deadlock:** the cleanup lock is never requested while a package lock is held, because cleanup finishes before the first run.
- **No self-contention:** within one command, runs are sequential, and different packages use different locks.
- **Alternatives:** accept the race; fall back to no sccache on contention (Q6 C); client-side mode (not spiked).

### D7. Report and metrics

`post_src_compile` and `post_src_install` write `sccache --show-stats --stats-format json` to `/var/tmp/mndz-sccache-stats/${CATEGORY}_${PF}.${EBUILD_PHASE}.json`. That directory is root:portage 2775, created by the setup lines. `reportScript` prints each file after a marker line, and `parseReport` sums across files:

- `stats.cache_hits.counts.Rust` and `stats.cache_misses.counts.Rust`;
- the `stats.not_cached` map, as counts by reason.

A missing or unparsable file counts as zero, the same leniency the existing parser has. `CacheReport` gains Rust hits, Rust misses, and the not-cached map. The log line adds `rust <hits>/<misses>`, and the `compile-cache` event adds `rust_hits`, `rust_misses`, and `rust_not_cached`.

- **Why per phase:** the server and its counters die with the phase.
- **Why the whole run:** dependencies built from source share the cache, so the report covers every package the run compiled, like ccache's counters do.

## Risks / Trade-offs

- [A broken sccache release at overlay `HEAD` breaks every Rust smoke run] → The self-skip lets its fix pass the gate; once that fix is committed, the image rebuilds. `--no-compile-cache` is the immediate workaround. README documents both.
- [The overlay drops `dev-util/sccache` before ::gentoo has 0.20 or later] → The image build fails with a cause that names sccache (spec). README says to keep the overlay package until ::gentoo catches up.
- [The image build now downloads `rust-bin` and may compile sccache] → Both are smoke-only binpkgs and land in `mndz-smoke-build-binpkgs`, so they compile at most once per version.
- [Smoke-built binaries carry remapped paths, unlike user builds] → They are path strings only. Smoke discards the binaries, and the spec states the behavior.
- [`env!("CARGO_MANIFEST_DIR")` values can come from another build directory (sccache \#2794)] → Accepted (Q5). Both values name a Portage build directory that is deleted after the build.
- [A second command waits behind a long gate on the same package] → It logs that it is waiting. This is rare, and `--no-compile-cache` avoids it.
- [Each phase's server walks the package's cache directory at start] → Bounded by the 4 GiB per-package limit. The spike showed no measurable start cost.
- [The higher default uses up to 24 GiB of the Docker disk] → Cleanup still keeps 2 GiB free. Operators who set the key keep their value. README notes the change.
- [ACCEPT_LICENSE in stage3 could mask a crate license] → `package.license` for `dev-util/sccache` in the builder stage only.

## Migration Plan

- **First run:** the first `smoke` or gated `update` after upgrading sees generator `smoke-4` and a sidecar without `sccache_overlay_version`. It rebuilds the image once. Existing package caches are kept, and the prepare helper adds `sccache/` on the next run of each package.
- **Rollback:** an older binary sees a different generator and rebuilds its own image. Leftover `sccache/` directories are harmless, count toward the budget, and go away with package cleanup or `--reset-compile-cache`.
- **Config:** an explicit `smoke-compile-cache-max-size` is unchanged. Only the default moves.

## Open Questions

- Should a Rust build failure in a run with the cache on mention the Rust cache and `--no-compile-cache`, the way configure failures do? This is deferrable: the operator can already rerun with `--no-compile-cache`. Decide after seeing real failures.
