# dev-util-sccache-seed Specification

## Purpose

Product truth for the `dev-util/sccache` overlay package seeded at 0.20.0: crates.io source, cache-backend and distributed USE flags, system zstd with a bundled fallback, compiler shims, distributed services, gated tests, smoke, and operator acceptance through the 0.20.1 bump.

## Requirements

### Requirement: Package identity and version pin

The seeded package SHALL be `dev-util/sccache` at Portage version `0.20.0`, matching published crate `sccache` 0.20.0 and GitHub tag `v0.20.0` of `mozilla/sccache`. The seed ebuild SHALL NOT use `0.20.1` or any newer version. The live filename SHALL be `sccache-0.20.0.ebuild` without a `-r0` suffix. A content-only fix after that version has merged SHALL be a new revision (`-rN`).

#### Scenario: Filename and upstream pin

- **WHEN** the seed package is added to the overlay
- **THEN** the ebuild path is `dev-util/sccache/sccache-0.20.0.ebuild` (or `sccache-0.20.0-rN.ebuild` only if a content revision is required)
- **AND** that ebuild's PV is `0.20.0`, not `0.20.1`

### Requirement: crates.io source distfile

The ebuild's primary `SRC_URI` SHALL fetch `https://crates.io/api/v1/crates/sccache/${PV}/download -> sccache-${PV}.crate`. The primary source SHALL NOT be the GitHub tag archive. A second `SRC_URI` entry SHALL name the assets crates tarball `sccache-${PV}-crates.tar.xz`.

#### Scenario: Primary SRC_URI form

- **WHEN** the seed ebuild is inspected
- **THEN** its primary source line fetches the crates.io download for `sccache` parameterized by `${PV}`
- **AND** no primary source line fetches a GitHub tag archive

### Requirement: Cache backends are off by default

The ebuild SHALL declare `IUSE` including `redis`, `memcached`, `s3`, `gcs`, `azure`, `gha`, `webdav`, `oss`, and `cos`, none of them default on. The build SHALL disable upstream default Cargo features. Each enabled flag SHALL enable the Cargo feature of the same name, and a disabled flag SHALL NOT.

#### Scenario: Default build is local-disk only

- **WHEN** the package is built with the default USE set
- **THEN** no backend Cargo feature is enabled
- **AND** the installed `sccache` still serves a local disk cache

#### Scenario: One backend flag

- **WHEN** the package is built with only `redis` enabled
- **THEN** the build enables the `redis` Cargo feature and no other backend feature

### Requirement: Distributed compilation flags

The ebuild SHALL declare `IUSE` including `dist-client` and `dist-server`, both off by default, mapping to the Cargo features of the same name. Neither flag SHALL be required by or require the other through `REQUIRED_USE`. `dist-server` SHALL install `/usr/bin/sccache-dist`, and without it that program SHALL NOT be installed.

#### Scenario: Server program only with dist-server

- **WHEN** the package is installed with `dist-server` disabled
- **THEN** `/usr/bin/sccache-dist` does not exist

#### Scenario: Server program installed

- **WHEN** the package is installed with `dist-server` enabled
- **THEN** `/usr/bin/sccache-dist` exists

### Requirement: Distributed services ship unconfigured

With `dist-server` enabled the install SHALL include an OpenRC init script and `conf.d` file and a systemd unit for each of the scheduler and the build server, plus example scheduler and server configuration under the package documentation directory. The install SHALL NOT create a live configuration under `/etc`, a user, or a group. Each service SHALL refuse to start while its configuration file is absent.

#### Scenario: Service files present

- **WHEN** the package is installed with `dist-server` enabled
- **THEN** init, `conf.d`, and systemd files exist for both the scheduler and the build server
- **AND** example configuration files are installed under the documentation directory

#### Scenario: Unconfigured start

- **WHEN** a service is started before the operator creates its configuration file
- **THEN** the start is refused without launching `sccache-dist`

### Requirement: Distributed server dependencies

With `dist-server` enabled, dependencies SHALL include `dev-libs/openssl` with a subslot rebuild operator, and runtime dependencies SHALL include `sys-apps/bubblewrap`. Disabling `dist-server` SHALL drop both atoms.

#### Scenario: Default drops server dependencies

- **WHEN** the ebuild is inspected with `dist-server` disabled
- **THEN** dependencies do not include `dev-libs/openssl` or `sys-apps/bubblewrap`

### Requirement: System zstd with a bundled fallback

The ebuild SHALL declare `IUSE` including `+system-zstd`. When enabled, the build SHALL link the system zstd and dependencies SHALL include `app-arch/zstd` with a subslot rebuild operator. When disabled, the build SHALL compile the bundled zstd and dependencies SHALL NOT include `app-arch/zstd`.

#### Scenario: Default links system zstd

- **WHEN** the package is built with the default USE set
- **THEN** the installed `sccache` lists `libzstd` among its dynamic dependencies

#### Scenario: Bundled zstd

- **WHEN** the package is built with `system-zstd` disabled
- **THEN** the installed `sccache` does not list `libzstd` among its dynamic dependencies

### Requirement: Compiler shims

The ebuild SHALL declare `IUSE` including `symlink`, off by default. When enabled, the install SHALL place `gcc`, `g++`, `cc`, and `c++` in `/usr/lib/sccache/bin` as links to `/usr/bin/sccache`, and SHALL NOT install a `rustc` shim, change `PATH`, or require eselect. When disabled, `/usr/lib/sccache/bin` SHALL NOT exist.

#### Scenario: Shims installed

- **WHEN** the package is installed with `symlink` enabled
- **THEN** each of the four names resolves to `/usr/bin/sccache`
- **AND** `/usr/lib/sccache/bin/rustc` does not exist

### Requirement: Test USE gate and skip list

The ebuild SHALL declare `IUSE` including `test` and SHALL set `RESTRICT` including `!test? ( test )`. The test phase SHALL run the upstream suite shipped in the crate, offline, using the crates tarball, and SHALL skip by name each test known to fail for a stated reason. Every skip entry SHALL carry a comment naming that reason. A build without `test` SHALL NOT run the suite.

#### Scenario: Test flag gates the suite

- **WHEN** the ebuild is inspected
- **THEN** `IUSE` includes `test` and `RESTRICT` includes `!test? ( test )`
- **AND** a build without `test` does not run the upstream suite

#### Scenario: Skips are explained

- **WHEN** the ebuild's skip list is inspected
- **THEN** the tests that need the crate-excluded `tests/test-crate` directory are skipped with a comment saying so
- **AND** every other skip entry has its own reason comment

### Requirement: Skip list is confirmed by emerge

The skip list SHALL be confirmed by the seed test emerge and, for the all-flags build, by the all-flags test emerge, because both are measured in the Portage sandbox. An entry that only a host spike has justified SHALL NOT be treated as confirmed.

#### Scenario: Missing entry found at the emerge

- **WHEN** a test emerge fails on a test that is not in the skip list
- **THEN** the failure is recorded with its cause
- **AND** the ebuild gains a commented skip entry only if the cause is outside the package

### Requirement: Installed programs

The install SHALL place `sccache` in `/usr/bin`. `QA_FLAGS_IGNORED` SHALL name every program path the install places in `/usr/bin`. The package SHALL NOT install a library.

#### Scenario: Program on PATH

- **WHEN** the package is installed
- **THEN** `/usr/bin/sccache` exists
- **AND** no library from this package is installed

### Requirement: Ebuild packaging shape

The ebuild SHALL inherit `cargo` and SHALL NOT inherit `mndz-cargo`. It SHALL set `CRATES` to the empty string and SHALL NOT declare `GIT_CRATES`. It SHALL set exactly one direct `RUST_MIN_VER` to a normalized three-component version greater than or equal to `1.91.0`.

#### Scenario: Cargo eclass tarball shape

- **WHEN** the seed ebuild is inspected
- **THEN** it inherits `cargo`, sets `CRATES=""`, and does not declare `GIT_CRATES`
- **AND** `RUST_MIN_VER` is a single three-component value of at least `1.91.0`

### Requirement: Metadata and KEYWORDS

`DESCRIPTION` SHALL summarize a compiler cache that wraps C, C++, and Rust compilers. `HOMEPAGE` SHALL be `https://github.com/mozilla/sccache`. `metadata.xml` SHALL declare GitHub remote-id `mozilla/sccache`, crates.io remote-id `sccache`, and a description for every USE flag the ebuild declares. `KEYWORDS` SHALL be exactly `~amd64 ~arm64 ~loong ~ppc64`.

#### Scenario: Keywords and upstream identity

- **WHEN** the seed ebuild and `metadata.xml` are inspected
- **THEN** `KEYWORDS` is the four-arch tilde set above
- **AND** `metadata.xml` names GitHub `mozilla/sccache` and crates.io `sccache`
- **AND** every flag in `IUSE` except `test` has a `metadata.xml` description

### Requirement: Seed crates publish

A crates tarball named `sccache-0.20.0-crates.tar.xz` SHALL be published to `mndz-overlay-assets` as release tag `sccache-0.20.0`, with `b3`, `sha256`, and `sha512` checksum sidecars committed under `dev-util/sccache/`. The tarball SHALL unpack with top-level directory `cargo_home/gentoo/`.

#### Scenario: Release asset name

- **WHEN** the seed assets release is inspected
- **THEN** it is tagged `sccache-0.20.0` and contains `sccache-0.20.0-crates.tar.xz`
- **AND** the matching checksum sidecars are committed under `dev-util/sccache/`

### Requirement: Published lock drives the seed pack

The 0.20.0 pack SHALL use the `Cargo.lock` inside the published `sccache` 0.20.0 crate. The pack SHALL NOT generate a lockfile and SHALL NOT clone the Git tag to obtain one.

#### Scenario: Lock source

- **WHEN** the seed pack runs for PV `0.20.0`
- **THEN** the lock that is packed is the one from the published crate
- **AND** `cargo generate-lockfile` is not run

### Requirement: Manifest and md5-cache bootstrap

The overlay SHALL carry a `Manifest` generated with Portage `ebuild … manifest` against the manager private distdir, covering the crates.io source distfile and the assets crates tarball, and SHALL carry `metadata/md5-cache/dev-util/sccache-0.20.0`.

#### Scenario: Both distfiles are manifested

- **WHEN** the seed overlay commit is inspected
- **THEN** `Manifest` lists `sccache-0.20.0.crate` and `sccache-0.20.0-crates.tar.xz`
- **AND** `metadata/md5-cache/dev-util/sccache-0.20.0` is present

### Requirement: Local cache smoke

The `smoke` definition for `dev-util/sccache` SHALL check the version against the PV under test, check `--help`, and run a local cache check against a temporary cache directory. The cache check SHALL compile one C file twice and build one library crate twice through the Rust wrapper, and SHALL pass only when statistics report a hit for each. It SHALL stop its server before it ends. A binary crate SHALL NOT be used for the Rust leg, because sccache does not cache binary crates.

#### Scenario: Cache hits

- **WHEN** `dev-util/sccache` is tested after installation
- **THEN** the version check passes against the installed PV
- **AND** the cache check reports a C hit and a Rust hit
- **AND** no sccache server is left running

#### Scenario: Cache never hits

- **WHEN** the second compile misses
- **THEN** the cache check fails

### Requirement: Seed emerge and smoke

The operator SHALL emerge `=dev-util/sccache-0.20.0` with the default USE set and without `test`. `sccache --version` SHALL exit successfully and report `0.20.0`, and `sccache --help` SHALL exit successfully. The `smoke` definition SHALL pass.

#### Scenario: Default seed smoke

- **WHEN** seed publish is complete and the operator emerges `=dev-util/sccache-0.20.0` with default USE and without `test`
- **THEN** the emerge succeeds
- **AND** `sccache --version` reports `0.20.0` and `--help` exits successfully
- **AND** the local cache check passes

### Requirement: Bump through 0.20.1

After the seed smoke, `outdated` for `dev-util/sccache` SHALL report `0.20.0` to `0.20.1`. `update` SHALL publish assets release `sccache-0.20.1` from the 0.20.1 crate's own lock, and SHALL write `sccache-0.20.1.ebuild` preserving the seed `IUSE` and program installs. The operator SHALL emerge that atom with the default USE set. `sccache --version` SHALL report `0.20.1`, and the `smoke` definition SHALL pass.

#### Scenario: outdated gap

- **WHEN** the operator runs `outdated` for `dev-util/sccache` after `0.20.0` is the newest overlay ebuild
- **THEN** the report shows `0.20.0` to `0.20.1`

#### Scenario: Default 0.20.1 install

- **WHEN** `update` has written `sccache-0.20.1.ebuild` and published release `sccache-0.20.1`
- **THEN** an emerge of `=dev-util/sccache-0.20.1` with the default USE set succeeds
- **AND** `sccache --version` reports `0.20.1`
- **AND** the new ebuild still declares the seed `IUSE`

#### Scenario: Different lock, different tarball

- **WHEN** the 0.20.1 pack runs
- **THEN** the crates tarball is built from the 0.20.1 crate's lock
- **AND** it is not a copy of the 0.20.0 tarball

### Requirement: Test emerge with default flags

After the default `0.20.1` smoke, the operator SHALL emerge `=dev-util/sccache-0.20.1` with `test` enabled and `FEATURES=test`, leaving every other flag at its default. That emerge SHALL run the upstream suite minus the skip list and succeed. `sccache --version` SHALL still report `0.20.1`, and the `smoke` definition SHALL pass.

#### Scenario: FEATURES=test on the bump

- **WHEN** the operator emerges `=dev-util/sccache-0.20.1` with `test` and `FEATURES=test` after the default 0.20.1 smoke
- **THEN** the emerge succeeds, including the test suite
- **AND** `sccache --version` still reports `0.20.1`

### Requirement: Test emerge with all flags

After the default-flags test emerge, the operator SHALL emerge `=dev-util/sccache-0.20.1` with `test`, every backend flag, `dist-client`, and `dist-server` enabled and `FEATURES=test`, leaving `symlink` and `system-zstd` at their defaults. That emerge SHALL succeed. `sccache --version` SHALL report `0.20.1`, `/usr/bin/sccache-dist` SHALL exist, and the `smoke` definition SHALL pass.

#### Scenario: All features compiled and tested

- **WHEN** the operator emerges `=dev-util/sccache-0.20.1` with all those flags and `FEATURES=test`
- **THEN** the emerge succeeds
- **AND** `sccache --version` reports `0.20.1` and `/usr/bin/sccache-dist` exists

### Requirement: Vendored zstd proof

After the test emerges, the operator SHALL emerge `=dev-util/sccache-0.20.1` with `system-zstd` disabled and every other flag at its default. That emerge SHALL succeed without network access to crates.io. `sccache --version` SHALL report `0.20.1`, and the installed `sccache` SHALL NOT list `libzstd` as a dynamic dependency.

#### Scenario: Bundled zstd offline

- **WHEN** the operator emerges `=dev-util/sccache-0.20.1` with `system-zstd` disabled
- **THEN** the emerge succeeds offline
- **AND** `sccache --version` reports `0.20.1`
- **AND** the binary's dynamic dependencies omit `libzstd`

### Requirement: Restore the default install

After the vendored proof, the operator SHALL emerge `=dev-util/sccache-0.20.1` again with the default USE set. The installed `sccache` SHALL link system `libzstd`, and `sccache --version` SHALL report `0.20.1`.

#### Scenario: Host returns to system zstd

- **WHEN** the operator emerges `=dev-util/sccache-0.20.1` with the default USE set after the vendored proof
- **THEN** the emerge succeeds
- **AND** the binary's dynamic dependencies include `libzstd`
- **AND** `sccache --version` reports `0.20.1`
