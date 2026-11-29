# Tasks

## 1. Policy and donor body

- [x] 1.1 Add `dev-util/sccache` to `hardcodedPolicies` with `policyArches`: GitHub `mozilla`/`sccache`, tag prefix `v`, `DepsAndAssets (Cargo Nothing Nothing CargoCratesIo)`, arches `["amd64", "arm64", "ppc64", "loong"]`. Verify a new `test/Test/Policy.hs` assertion that `lookupPolicy` returns that source, provenance `CargoCratesIo`, both subdirectories unset, and the four-arch list, and that `lookupLaneArches` returns the same list.
- [x] 1.2 Preserve the `sccache` donor body across a Cargo rewrite from a `0.20.0`-shaped donor to PV `0.20.1`: `IUSE` still contains every backend flag, `dist-client`, `dist-server`, `+system-zstd`, `symlink`, and `test`; the `/usr/bin/sccache` install, shim install, service install, `src_test` skip list, `RESTRICT`, and `QA_FLAGS_IGNORED` remain; the primary source stays the crates.io download; `KEYWORDS` stays inside the four arches; files under `files/` are not rewritten. Verify with a fixture in `test/Test/EbuildEdit.hs` beside the `cargo-update` donor test.
- [x] 1.3 Run `just check` and `openspec validate add-dev-util-sccache --type change --strict`. Verify both exit 0.

## 2. Smoke definition

- [x] 2.1 Add `sccacheDef` to `src/Smoke/Definitions.hs` and register it for `dev-util/sccache`: a version check (`sccache --version` against the PV under test), a `--help` check, and a local cache check that uses a temporary `SCCACHE_DIR` in the smoke user's home, starts a server, compiles `hello.c` twice, builds a `cargo new --lib` crate twice with `RUSTC_WRAPPER=sccache`, reads `--show-stats`, requires a C hit and a Rust hit, and stops the server. The definition names the Rust toolchain as an extra atom (with its keyword acceptance if needed) so the Rust leg has a compiler, and declares no network use. Verify with `test/Test/SmokeDefinitions.hs` cases using scripted responses: all three checks pass when stats show both hits, the cache check fails when the second compile misses, and the server stop command runs in both cases.
- [x] 2.2 Confirm the smoke image already provides a C compiler and that the Rust toolchain atom resolves in the smoke container. Verify with a manual `smoke` dry look at the definition's atoms and the image package list; record the result in the task notes. If the compiler is missing, add it as an extra atom. Result: the smoke image has gcc 16.2.1 (`/usr/sbin/gcc`, `cc`). Gentoo has no `virtual/rust`, so the extra atom is `dev-lang/rust-bin`, stable on amd64 at 1.99.1, and needs no keyword acceptance.
- [x] 2.3 Confirm no operator-facing CLI or config changes, so `README.md`, `CONTRIBUTING.md`, and `AGENTS.md` need no edit under `project-docs`. Verify with a search of those three files for any list of seeded packages; if one exists, add `dev-util/sccache` to it.
- [x] 2.4 Run `just check`. Verify it exits 0.

## 3. Overlay seed ebuild

- [x] 3.1 Add `dev-util/sccache/sccache-0.20.0.ebuild` and `metadata.xml` in the overlay checkout on a branch. Primary `SRC_URI` is `https://crates.io/api/v1/crates/sccache/${PV}/download -> sccache-${PV}.crate` plus the assets crates tarball. `inherit cargo` (plus `systemd`) only, never `mndz-cargo`. `CRATES=""`, no `GIT_CRATES`. `IUSE="+system-zstd symlink dist-client dist-server redis memcached s3 gcs azure gha webdav oss cos test"`, `RESTRICT="!test? ( test )"`. Dependencies, `OPENSSL_NO_VENDOR`, `ZSTD_SYS_USE_PKG_CONFIG`, feature list, shims, and `CARGO_SKIP_TESTS` follow design.md. `KEYWORDS="~amd64 ~arm64 ~loong ~ppc64"`, `HOMEPAGE` `https://github.com/mozilla/sccache`, one direct `RUST_MIN_VER` filled in from the harvest (at least `1.91.0`), `QA_FLAGS_IGNORED` naming `/usr/bin/sccache` and `/usr/bin/sccache-dist`. `metadata.xml` has GitHub `mozilla/sccache`, crates.io `sccache`, and a description for every flag except `test`. Verify the ebuild text contains those flags, the crates.io URL, and the skip-list comments, and does not inherit `mndz-cargo`.
- [x] 3.2 Author the service files under `dev-util/sccache/files/` from upstream's distributed-compilation documents: an OpenRC init script and `conf.d` file for the scheduler and for the build server, a systemd unit for each, and example `scheduler.conf` and `server.conf` installed under `/usr/share/doc/${PF}`. Each service refuses to start without its config file. Verify with `bash -n` on the init scripts, `systemd-analyze verify` on the units, and an ebuild install-phase listing that shows all eight service and example files only when `dist-server` is enabled.

## 4. Seed assets

- [x] 4.1 In the materialize image, download the published `sccache` 0.20.0 crate, unpack it, run `pycargoebuild --use-crate-tarball` on the unpacked crate, and pack `sccache-0.20.0-crates.tar.xz` with the `cargo_home/gentoo/` prefix and the hermetic tar/xz rules. Do not clone the Git tag and do not run `cargo generate-lockfile`. Verify the unpacked crate contains `Cargo.lock`, and the tarball members start with `cargo_home/gentoo/`.
- [x] 4.2 Write the pycargoebuild `CRATES` (empty), license block, and harvested `RUST_MIN_VER` into the 0.20.0 ebuild without removing `IUSE`, the feature selection, `src_install`, or `src_test`. Publish assets release `sccache-0.20.0` with the crates tarball and `b3`, `sha256`, and `sha512` sidecars under `dev-util/sccache/`, GPG-signed. That publish updates `mndz-overlay-assets`. Run `ebuild … manifest` against the manager private distdir and package `egencache`. Verify `Manifest` lists `sccache-0.20.0.crate` and `sccache-0.20.0-crates.tar.xz`, `metadata/md5-cache/dev-util/sccache-0.20.0` exists, and the ebuild still has the task 3.1 USE contract. Commit the overlay seed signed. Do not push the overlay or the manager repo unless the operator asks.
- [x] 4.3 Run `outdated` for `dev-util/sccache` and read the runtime-lane report. Verify every one of `amd64`, `arm64`, `ppc64`, `loong` has a lane whose Rust ceiling is at least `RUST_MIN_VER`, or record which lane the planner drops.

## 5. Seed emerge

- [x] 5.1 Ask the operator to emerge `=dev-util/sccache-0.20.0` with the default USE set and without `test`, then run `smoke` for `dev-util/sccache`. Verify the emerge succeeds, `sccache --version` reports `0.20.0`, `--help` exits 0, the smoke passes, and the binary's dynamic dependencies include `libzstd`.

## 6. Bump to 0.20.1

- [x] 6.1 Run `outdated` for `dev-util/sccache`. Verify it reports `0.20.0` to `0.20.1` and exits 0.
- [x] 6.2 Ask the operator to run `update` for `dev-util/sccache` on a TTY. Verify it publishes assets release `sccache-0.20.1` with the crates tarball and three sidecars, that the tarball differs from the `0.20.0` one, writes `sccache-0.20.1.ebuild` whose primary source is the crates.io download and that keeps the task 3.1 USE contract, and that the update smoke gate passes. Manifest, md5-cache, and the overlay and assets commits are signed. Do not push the overlay or the manager repo unless the operator asks.
- [x] 6.3 Not run as a separate emerge. The 6.2 `update` smoke gate already built `=dev-util/sccache-0.20.1` with the default USE set in the smoke container and passed the version, `--help`, and cache checks. The host emerges in 7.1 and 7.4 cover 0.20.1 on the host.

## 7. Test emerges and zstd proof

- [x] 7.1 Ask the operator to emerge `=dev-util/sccache-0.20.1` with `USE=test` and `FEATURES=test`, leaving the other flags at their defaults. Verify the emerge succeeds, including the suite minus the skip list, and `sccache --version` still reports `0.20.1`. If a test outside the skip list fails because of the sandbox, add a commented entry in a new revision only if `0.20.1` has already merged, then re-run.
- [x] 7.2 Ask the operator to emerge `=dev-util/sccache-0.20.1` with `test`, every backend flag, `dist-client`, and `dist-server` enabled, `symlink` and `system-zstd` at defaults, and `FEATURES=test`. Verify the emerge succeeds, `sccache --version` reports `0.20.1`, `/usr/bin/sccache-dist` exists, and `smoke` still passes. Record which `dist` or `oauth` tests needed skip entries and whether `dev-build/cmake` was required. Fold the entries into the ebuild with a comment each.
- [x] 7.3 Ask the operator to emerge `=dev-util/sccache-0.20.1` with `system-zstd` disabled and the other flags at defaults. Verify the emerge succeeds without fetching crates during the build, `sccache --version` reports `0.20.1`, and the binary's dynamic dependencies omit `libzstd`.
- [x] 7.4 Ask the operator to emerge `=dev-util/sccache-0.20.1` again with the default USE set. Verify the emerge succeeds, `sccache --version` reports `0.20.1`, and the binary's dynamic dependencies include `libzstd`.
- [x] 7.5 Run `just check` and `openspec validate add-dev-util-sccache --type change --strict`. Verify both exit 0.

## Workflow follow-up

- Archive with `openspec archive` after task 7.4. Sync both deltas. Extend the `cargo-crates-assets` Purpose line so its package list includes `dev-util/sccache`. Do not push the overlay or the manager repo unless the operator asks.
- Update the `sccache-explore-paused` memory and wiki handoff to record that the package landed.
