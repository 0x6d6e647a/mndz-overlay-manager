# Design

## Context

See proposal.md for why this package is being added. The `CargoCratesIo` materialize, provenance checks, and donor-ebuild rewrite already exist and carry `dev-util/cargo-update` and `dev-util/cargo-outdated`. `update` selects only the newest comparable GitHub tag, so the `0.20.0` seed cannot be produced by `update dev-util/sccache`. The seed assets follow the same hand route as the earlier Cargo seeds, because the `seed` command is parked behind test-enabled smoke.

Measured on the 0.20.0 and 0.20.1 crates (spikes, not committed):

- The crate ships `Cargo.lock` (493 packages, no git dependencies) and sets `rust-version = 1.91.0`, edition 2024. The 0.20.1 lock differs from 0.20.0 (`gloo-timers` and `opendal-layer-retry` are gone), so the second pack is a real repack.
- The default Cargo feature `all` enables every backend plus `dist-client`. `dist-server` is separate and adds the `sccache-dist` binary.
- Dependency size by feature: no features 174 crates (native dependency `zstd-sys` only), `memcached` 236, `redis` 270, any HTTP backend or `dist-client` 274 to 359 (adds reqwest, rustls, and the C library `aws-lc-sys`), `dist-server` 314 (adds `openssl-sys`, `ring`, `libmount`), default 413. TLS is rustls, so OpenSSL matters only for `dist-server`.
- A local-only release build takes 1m34s and links system `libzstd` when `ZSTD_SYS_USE_PKG_CONFIG=1`. An all-features build takes 6m08s.
- With a local server, a C compile through `sccache gcc` hits on the second run. A binary crate through `RUSTC_WRAPPER` is not cacheable, so a Rust check must build a `--lib` crate.
- The crates.io crate excludes `tests/test-crate`. Twelve tests (`cache_hit_rate` two, `sccache_cargo` ten) need it. Two `test_assembler_affects_cache` tests also failed under gcc 16 on the spike host. Everything else in the suite passed.
- `smoke` containers have no loopback (no `NET_ADMIN`), so the upstream server tests cannot run there. The test emerges are therefore operator-run under Portage (TF-1/IR-1 gap).

## Goals / Non-Goals

**Goals:**

- Register one `CargoCratesIo` policy row limited to four arches, a donor-preservation test so the `0.20.1` rewrite keeps the USE contract, and a smoke definition that proves the cache works.
- Seed an ebuild whose default build is the fast local-disk binary linking system zstd, with each remote backend, distributed mode, bundled zstd, and shims one flag away.
- Pack `0.20.0` from the published crate inside the materialize image, then let `update` pack `0.20.1` from its own lock.

**Non-Goals:**

- A new materialize code path, a `cargo generate-lockfile` step, or packing a second lock for the excluded `tests/test-crate`.
- `smoke --test`, the `seed` command, or any change to how `update` picks versions.
- Live `/etc` configuration, `acct-user` packages, or a `rustc` shim.

## Decisions

### Provenance is the published crate

Policy is `DepsAndAssets` Cargo, provenance `CargoCratesIo`, GitHub `mozilla`/`sccache`, tag prefix `v`, no lock subdirectory, no package subdirectory, runtime-lane allowlist `amd64 arm64 ppc64 loong`. The seed pack downloads `sccache-0.20.0.crate`, runs `pycargoebuild --use-crate-tarball` on the unpacked crate, and packs `sccache-0.20.0-crates.tar.xz` with prefix `cargo_home/gentoo/`.

Alternative: the GitHub tag (`CargoGitTag`). That keeps the twelve `test-crate` tests but needs `itoa@0.3.4`, which is absent from the root lock, so the pack would need a second lock. That is a manager change for a handful of tests, so it is out of scope.

### One flag per backend, all off

`IUSE="+system-zstd symlink dist-client dist-server redis memcached s3 gcs azure gha webdav oss cos test"`. `src_configure` builds a feature list from `usev` of each flag and passes it with default features disabled, so the default is the 174-crate local build. The flag names equal the Cargo feature names, so no mapping table exists to drift.

Alternatives: a curated subset drops backends that work; one coarse `remote` flag cannot select just redis and always pulls `aws-lc-sys`.

### system-zstd with a bundled fallback

`+system-zstd` sets `ZSTD_SYS_USE_PKG_CONFIG=1` and adds `app-arch/zstd:=`. Unset, the variable is left out and the bundled zstd compiles with the C compiler already required. This follows the `+system-*` pattern of `cargo-update` and needs its own offline vendored proof emerge.

### Dependencies

- `system-zstd? ( app-arch/zstd:= )` in `DEPEND` and `RDEPEND`.
- `dist-server? ( dev-libs/openssl:= )` in `DEPEND` and `RDEPEND`, and `sys-apps/bubblewrap` in `RDEPEND`. `OPENSSL_NO_VENDOR=1` is exported when `dist-server` is on so `openssl-sys` never builds a bundled copy.
- `BDEPEND`: `virtual/pkgconfig` when `system-zstd`, and `dev-build/cmake` when any of `s3 gcs azure gha webdav oss cos dist-client redis` is enabled, because the HTTP backends build `aws-lc-sys` and `redis` pulls rustls. The `cmake` atom is conservative, and `redis` may not need it; the all-flags emerge confirms both.

### Distributed services

With `dist-server`, the ebuild installs `sccache-dist`, then for each of scheduler and build server an OpenRC init script, a `conf.d` file, and a systemd unit from the overlay `files/` directory, plus example `scheduler.conf` and `server.conf` under `/usr/share/doc/${PF}`. Each service refuses to start without its config file (`required_files` for OpenRC, `ConditionPathExists` for systemd), so a fresh install does nothing until the operator copies and edits an example. The build server needs root and bubblewrap by upstream design, so no service user is created. The files are authored from upstream's distributed-compilation documents, not copied from another overlay.

Alternative: ship the binary without services. That contradicts the chosen scope and leaves the operator to write units.

### Shims

`symlink` installs `gcc`, `g++`, `cc`, and `c++` in `/usr/lib/sccache/bin`, each a link to `/usr/bin/sccache`. The operator puts that directory first in `PATH`. There is no `rustc` shim, because Rust callers set `RUSTC_WRAPPER` and the cc-rs name handling mishandles a literal `sccache` name. The flag is off by default, since a `PATH` change is an operator workflow, not a package default.

### Tests and the skip list

`RESTRICT="!test? ( test )"`. `src_test` calls `cargo_src_test` and sets `CARGO_SKIP_TESTS` with one commented entry per skip. The initial entries are the twelve `test-crate` tests and the two `test_assembler_affects_cache` tests. That list was measured on the host with gcc 16 and the minimal feature set, so the default test emerge confirms it and the all-flags test emerge confirms a second list: `tests/dist.rs` compiles only when both dist features are on and starts `sccache-dist` under bubblewrap, which the emerge sandbox may refuse. Entries for `dist` are written from that emerge, not guessed.

Alternative: a host spike now for the all-flags list. It measures the host, not the sandbox, so the emerge would repeat it.

### Smoke

`sccacheDef` has three checks: `--version` against the PV under test, `--help`, and a local cache check. The cache check runs in the non-root smoke user's home with a temporary `SCCACHE_DIR`, starts a server, compiles a `hello.c` twice, builds a `cargo new --lib` crate twice with `RUSTC_WRAPPER=sccache`, reads `--show-stats` for a hit on each, and stops the server. It needs no network. The definition names the Rust toolchain as an extra atom so the Rust leg has a compiler. `smoke` runs with the default USE, so it always exercises the fast local build.

### Test and rewrite coverage in the manager

A policy lookup test asserts the source, provenance, and four-arch allowlist. A donor-preservation fixture in `test/Test/EbuildEdit.hs`, beside the `cargo-update` case, rewrites a `0.20.0`-shaped donor to `0.20.1` and checks the flags, the program and service installs, the skip list, and the crates.io source line. A smoke definition test with scripted command responses covers the three checks and the failure when the second compile misses.

### Proof order

Default `0.20.0` emerge and smoke; `outdated`; `update`; default `0.20.1` emerge and smoke; default-flags `FEATURES=test`; all-flags `FEATURES=test`; `-system-zstd` offline proof; default reinstall. The two test emerges and the proofs are operator-run, as the `cargo-update` seed was.

## Risks / Trade-offs

- [Skip list measured on the host, not in the Portage sandbox] → The default test emerge confirms it, and a miss is fixed before `0.20.0` merges or in a `-rN` after.
- [Unmeasured all-flags skip list: `tests/dist.rs`, `tests/oauth.rs`] → Written from the all-flags emerge failures with a reason per entry. The all-flags emerge takes about 6 to 13 minutes of build plus the suite.
- [`dev-build/cmake` may be strictly needed or not for the HTTP backends] → Conservative `BDEPEND` now; the all-flags emerge shows whether it can drop.
- [`aws-lc-sys` and `ring` are unproven on `loong` and `ppc64`] → Only reachable with a backend or dist flag on. The default build and smoke avoid them, and the amd64 lanes carry the all-flags proof.
- [`loong` or `ppc64` runtime-lane Rust ceiling below `1.91.0`] → Lane planning drops a lane below `RUST_MIN_VER`. Check the `outdated` lane report at seed time.
- [Each smoke run builds sccache from source] → Defaults keep that to the 1m34s local build.
- [The `0.20.0` to `0.20.1` lock change moves a feature edge] → That is the intended test of repacking, and `update` must publish a different tarball.
- [A `0.20.0` emerge that fails before merge] → Edit that ebuild in place. Use `-rN` only after `0.20.0` has merged.
- [Publishing the assets release pushes `mndz-overlay-assets`] → That publish is part of the seed and of `update`. Leave overlay and manager commits unpushed until the operator asks.

## Migration Plan

1. Land the policy row, smoke definition, and tests on a manager branch and pass `just check`.
2. Add the donor ebuild, `metadata.xml`, and `files/` in the overlay, pack and publish `sccache-0.20.0` from the materialize image, manifest, `egencache`, and a signed overlay commit. Do not push the overlay.
3. The operator emerges and smokes `0.20.0`, then runs `outdated` and `update` on a controlling TTY.
4. The operator runs the `0.20.1` default, default-flags test, all-flags test, vendored-zstd, and default-again emerges.
5. After those succeed, sync the deltas and archive this change.

Rollback before the operator emerge is to drop the unpublished overlay commit. After a merged `0.20.0`, a broken body is a new revision.

## Open Questions

- Whether `symlink` gets its own operator emerge. The all-flags emerge leaves it at its default, so the shims are checked by inspection of the ebuild only. Adding an emerge later changes one operator step and no code or spec scenario beyond a new one.
