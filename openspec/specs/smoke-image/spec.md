# smoke-image Specification

## Purpose

Provide a minimal Gentoo image, separate from the materialize image, that `smoke` containers start from, so installs are tested against a clean system with nothing extra installed.

## Requirements

### Requirement: Smoke uses its own image

`smoke` containers, including the gated smoke runs of `update`, SHALL start from the image tagged `mndz-overlay-manager/smoke:local`. Smoke containers SHALL NOT start from the materialize image, and `MNDZ_MATERIALIZE_IMAGE` SHALL NOT affect them. `update` SHALL build or use the smoke image only when at least one unit needs work. `outdated` and `gencache` SHALL NOT build or use the smoke image.

#### Scenario: Materialize override is ignored

- **WHEN** `MNDZ_MATERIALIZE_IMAGE` is set and the operator runs `smoke`
- **THEN** smoke containers are created from `mndz-overlay-manager/smoke:local`

#### Scenario: Update does not build it

- **WHEN** the operator runs `update` on a host with no smoke image and no selected package needs work
- **THEN** no smoke image is built

#### Scenario: Update with work builds it

- **WHEN** the operator runs `update` on a host with no smoke image and a package needs work
- **THEN** the smoke image is built before that unit's first gated run

#### Scenario: Gated runs ignore the materialize override

- **WHEN** `MNDZ_MATERIALIZE_IMAGE` is set and `update` gates a unit
- **THEN** the gated run containers are created from `mndz-overlay-manager/smoke:local`

### Requirement: Smoke image contents are minimal

The generated recipe SHALL start from the official `gentoo/stage3` glibc OpenRC flavor for the host architecture, pinned by digest. It SHALL upgrade Portage, run `emerge --update --deep --newuse @world`, and install `sys-process/time` and `dev-util/ccache`. It SHALL NOT install language toolchains, fetch tools, version-control tools, or any overlay package, apart from the sccache binary and wrapper under `/opt/mndz-compile/bin/`.

#### Scenario: No toolchains

- **WHEN** the smoke image is built
- **THEN** a container from it has no `go`, `node`, `bun`, `cargo`, `rustc`, or `sbcl` on `PATH`

#### Scenario: GNU time is present

- **WHEN** the smoke image is built
- **THEN** `/usr/bin/time --version` in a container from it identifies GNU Time

#### Scenario: ccache is present

- **WHEN** the smoke image is built
- **THEN** `ccache --version` succeeds in a container from it

### Requirement: Smoke image builds read the managed tree

Each recipe `RUN` that invokes Portage SHALL bind the managed Gentoo tree read-only at `/var/db/repos/gentoo` from a build context that excludes the tree's git metadata. The recipe SHALL NOT run a tree sync, and the built image SHALL NOT contain a Gentoo tree.

#### Scenario: No baked tree

- **WHEN** the smoke image is built
- **THEN** a container from it without a tree mount has no ebuilds under `/var/db/repos/gentoo`

### Requirement: Smoke image recipe leaves Portage sandboxes on

The recipe SHALL NOT remove `sandbox`, `usersandbox`, `userpriv`, `network-sandbox`, `ipc-sandbox`, or `pid-sandbox` from `FEATURES`, in the image environment or in Portage configuration files.

#### Scenario: Default sandbox features

- **WHEN** `portageq envvar FEATURES` runs in a container from the smoke image
- **THEN** the output includes `network-sandbox`, `ipc-sandbox`, `pid-sandbox`, `sandbox`, `usersandbox`, and `userpriv`

### Requirement: Smoke image build does not share Portage caches with materialize

Portage download and binary-package caches used while building the smoke image SHALL be distinct from the caches used by the materialize image build.

#### Scenario: Distinct cache identities

- **WHEN** the generated smoke recipe and the generated materialize recipe are compared
- **THEN** no build cache mount identity appears in both

### Requirement: Smoke image sidecar

After a successful build the program SHALL record the image in `<cache>/mndz/overlay-manager/smoke/image.json`, with the image id, tag, recipe generator identity, stage3 digest, managed tree commit, the `dev-util/sccache` version found at overlay `HEAD` (or that none was found), build time, and last base check time. The last generated recipe SHALL be kept next to it.

#### Scenario: Sidecar after first build

- **WHEN** `smoke` builds the image on a host with no smoke image
- **THEN** `smoke/image.json` exists and records the image id and the stage3 digest it was built from

#### Scenario: sccache version recorded

- **WHEN** the overlay's `HEAD` has `dev-util/sccache-0.20.1.ebuild` and the image is built
- **THEN** `smoke/image.json` records `0.20.1` as the overlay sccache version

### Requirement: When the smoke image is built

`smoke`, and `update` when it needs the smoke image, SHALL build the image when no image is recorded, when the recorded image id no longer exists in Docker, when the recorded generator identity differs from the program's, when the base check finds a different stage3 digest, when the `dev-util/sccache` version at overlay `HEAD` differs from the recorded one, or when `smoke-image-refresh-interval` has passed since the recorded build time. Otherwise it SHALL reuse the recorded image. A changed managed tree commit alone, or any other overlay commit, SHALL NOT cause a build.

#### Scenario: Recorded image is reused

- **WHEN** the recorded image exists, its generator identity matches, the base check is not due, and the refresh interval has not passed
- **THEN** `smoke` does not run `docker build`

#### Scenario: Tree moved

- **WHEN** only the managed tree commit differs from the one in the sidecar
- **THEN** `smoke` does not run `docker build`

#### Scenario: Recipe changed

- **WHEN** the sidecar's generator identity differs from the program's
- **THEN** `smoke` builds a new image before any run

#### Scenario: Update reuses the recorded image

- **WHEN** `update` needs the smoke image and the recorded image exists with a matching generator identity
- **THEN** `update` does not run `docker build` for the smoke image

#### Scenario: sccache bump committed

- **WHEN** `update` commits `dev-util/sccache-0.20.2` and a later command needs the smoke image recorded with `0.20.1`
- **THEN** that command builds a new image before any run

#### Scenario: Unrelated overlay commit

- **WHEN** the overlay's `HEAD` moved but its `dev-util/sccache` version matches the sidecar
- **THEN** `smoke` does not run `docker build`

#### Scenario: Refresh interval passed

- **WHEN** the stage3 digest is unchanged and the recorded build time is older than `smoke-image-refresh-interval`
- **THEN** `smoke` builds a new image against the current managed tree before any run

### Requirement: Smoke image base freshness check

When `materialize-base-check-interval` has passed since the smoke sidecar's last base check, `smoke` SHALL read the current digest of the stage3 tag from the registry without pulling. A different digest SHALL cause a build from the new digest. The same digest SHALL record the check time. A failed request SHALL keep the image, warn, and leave the check due.

#### Scenario: Newer stage3

- **WHEN** the check is due and the registry digest differs from the recorded one
- **THEN** `smoke` builds a new image from the new digest

#### Scenario: Registry unreachable

- **WHEN** the check is due and the registry request fails
- **THEN** `smoke` keeps the image, logs a warning, and continues

### Requirement: Smoke image failures stop the command

A host architecture with no official stage3 flavor, a failed `docker build`, or a registry failure on a host with no recorded image SHALL make `smoke` exit with status `1` before any run, with an error naming the cause. In `update`, the same failures SHALL be treated as specified by `update-smoke-gate` for unready gate prerequisites. No unit SHALL be published or committed, and the command SHALL exit with status `1`.

#### Scenario: Build fails

- **WHEN** `docker build` of the smoke image exits non-zero
- **THEN** `smoke` exits with status `1` and no run is performed

#### Scenario: Build fails during update

- **WHEN** `update` needs the smoke image and its `docker build` exits non-zero
- **THEN** no unit of that command is committed and `update` exits with status `1` naming the cause

### Requirement: Previous smoke image is removed

After a successful build that replaces a recorded image, the program SHALL remove the previous smoke image when no container uses it. It SHALL NOT remove the materialize image or prune the build cache.

#### Scenario: Rebuild leaves one smoke image

- **WHEN** a new smoke image is built after a stage3 digest change
- **THEN** the previous smoke image id no longer exists in Docker
- **AND** the materialize image is unchanged

### Requirement: Smoke image build keeps built binary packages

Each recipe `RUN` that invokes Portage SHALL build binary packages for what it compiles and SHALL install from them when they match, using a binary-package build cache mount used only by the smoke image build. A package that has no binary on the Gentoo binhost SHALL therefore be compiled at most once while that build cache survives.

#### Scenario: Rebuild after a stage3 change

- **WHEN** the smoke image was built once, compiling a package the binhost lacks, and is built again from a new stage3 digest
- **THEN** the second build installs that package from the build cache instead of compiling it

#### Scenario: Cache identity is smoke-only

- **WHEN** the generated smoke recipe is inspected
- **THEN** its binary-package cache mount identity does not appear in the materialize recipe

### Requirement: Smoke image carries the Rust compile cache tool

The smoke image SHALL contain an sccache binary of version 0.20.0 or later at `/opt/mndz-compile/bin/sccache`, and the wrapper `/opt/mndz-compile/bin/mndz-rustc-wrapper` that runs it. The binary SHALL be built from the overlay's committed `HEAD` together with the managed tree, preferring the higher version. The image SHALL NOT record sccache as an installed Portage package.

#### Scenario: sccache is present outside Portage

- **WHEN** the smoke image is built
- **THEN** `/opt/mndz-compile/bin/sccache --version` succeeds in a container from it
- **AND** `/usr/bin/sccache` does not exist and Portage lists no installed `dev-util/sccache`

#### Scenario: Uncommitted overlay edits are not used

- **WHEN** the overlay worktree has an uncommitted edit to `dev-util/sccache` and the smoke image is built
- **THEN** the image's sccache is built from the committed ebuild

### Requirement: Smoke image builds read the committed overlay

The recipe step that builds sccache SHALL see the overlay's committed `HEAD`, without git metadata, read-only as a Portage repository. No other recipe step SHALL see the overlay, and the built image SHALL NOT contain it.

#### Scenario: No baked overlay

- **WHEN** the smoke image is built
- **THEN** a container from it without an overlay mount has no ebuilds under `/var/db/repos/mndz`

### Requirement: A failed sccache build fails the smoke image build

When the smoke image must be built, a failure to build sccache, or to read the overlay's committed `HEAD`, SHALL fail the image build and SHALL be handled like any other failed smoke image build, with an error naming the sccache build as the cause.

#### Scenario: No usable sccache

- **WHEN** neither the overlay's `HEAD` nor the managed tree offers `dev-util/sccache` 0.20.0 or later and the image must be built
- **THEN** `smoke` exits with status `1` before any run, naming the sccache build as the cause

#### Scenario: sccache build fails during update

- **WHEN** `update` needs the smoke image and compiling sccache fails
- **THEN** no unit of that command is committed and `update` exits with status `1`

### Requirement: Smoke image refresh interval

The config key `smoke-image-refresh-interval` SHALL set the longest time a smoke image is used before it is refreshed against the current managed tree. It uses the duration format of `materialize-base-check-interval` and defaults to seven days. It SHALL apply to the native smoke image and to the prefix image's refresh layer. An invalid value SHALL be a configuration error. The materialize image SHALL NOT use it.

#### Scenario: Default interval

- **WHEN** the config file has no `smoke-image-refresh-interval` and the native smoke image was built eight days ago
- **THEN** the next command that needs the native smoke image builds a new one

#### Scenario: Invalid interval

- **WHEN** the config file sets `smoke-image-refresh-interval = "soon"`
- **THEN** the program reports a configuration error and exits with status `1`
