# Proposal

## Why

`sccache` is the shared compile cache the smoke and update pipeline wants for C and Rust builds, and the mndz overlay has no `dev-util/sccache` ebuild. `::gentoo` stops at 0.18.0, while upstream 0.20.0 adds Rust `SCCACHE_BASEDIRS`, which is what lets a version bump hit the cache. The manager has no policy or smoke definition for the package, so `outdated` and `update` cannot carry it.

## What Changes

- Seed `dev-util/sccache` at Portage version `0.20.0` from the published crates.io crate, one release behind `0.20.1`.
- Register the package as `DepsAndAssets` Cargo with provenance `CargoCratesIo`, GitHub owner `mozilla`, repository `sccache`, tag prefix `v`, restricted to the `amd64`, `arm64`, `ppc64` and `loong` runtime lanes.
- Offer one USE flag per cache backend (`redis memcached s3 gcs azure gha webdav oss cos`), `dist-client`, `dist-server`, `+system-zstd`, `symlink`, and `test`. Every backend and distributed flag is off by default, so the default build is local-disk only.
- Ship `sccache-dist` with scheduler and build-server service files (OpenRC and systemd) and example configuration when `dist-server` is on.
- Add a `sccache` smoke definition: version, help, and a local cache check that hits for a C compile and for a Rust `--lib` build.
- Prove the seed with emerge and smoke, then `outdated`, then `update` to `0.20.1`, then emerge and smoke again, then a default-flags `FEATURES=test` emerge, an all-flags `FEATURES=test` emerge, and a vendored-zstd proof emerge with a restore of the default.

## Non-goals

- Compiler shims for `rustc`, versioned shims, or eselect integration. The `symlink` flag installs plain `gcc`, `g++`, `cc` and `c++` links only.
- `acct-user` or `acct-group` packages, or any live `/etc` configuration for the distributed services.
- Running the upstream integration scripts that need Docker (redis, memcached, S3 containers).
- The twelve upstream tests that need `tests/test-crate`, which the crates.io crate excludes. They are skipped, not repackaged.
- Implementing `smoke --test` or the parked `seed` command. Steps that need them stay operator-run.
- Changing the existing `CargoCratesIo` materialize machinery or the runtime-lane planner.
- Any change to the CLI surface, so no README, CONTRIBUTING or AGENTS update is expected.

## Capabilities

### New Capabilities

- `dev-util-sccache-seed`: Overlay seed truth for `dev-util/sccache` at `0.20.0`: crates.io source, backend and distributed USE flags, system zstd, shims, services, gated tests, smoke, assets publish, and operator acceptance through the `0.20.1` bump, the two test emerges, and the vendored-zstd proof.

### Modified Capabilities

- `cargo-crates-assets`: Add the hardcoded `dev-util/sccache` policy row with its four-arch lane allowlist, and require that a Cargo rewrite keep the sccache donor body (USE flags, conditional dependencies, feature selection, program and shim install, service install, and test skip list).

## Impact

- Manager policy, smoke definition, and their tests (`src/Update/Hardcoded.hs`, `src/Smoke/Definitions.hs`, `test/Test/Policy.hs`, `test/Test/EbuildEdit.hs`, `test/Test/SmokeDefinitions.hs`).
- New overlay files under `dev-util/sccache/` (ebuild, `metadata.xml`, `files/` service and config files, `Manifest`, md5-cache).
- Signed assets releases `sccache-0.20.0` (seed pack) and `sccache-0.20.1` (`update`). The two locks differ, so the second pack is a real repack.
- Operator emerges on the host: default `0.20.0`, default `0.20.1`, default-flags `FEATURES=test`, all-flags `FEATURES=test`, a `-system-zstd` proof, and a final default reinstall.
- The smoke image builds sccache from source per run. With every backend off the build is about a quarter of the all-features cost.
