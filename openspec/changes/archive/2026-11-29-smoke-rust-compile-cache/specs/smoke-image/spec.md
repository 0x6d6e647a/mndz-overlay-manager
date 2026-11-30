# Spec Delta

## ADDED Requirements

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

## MODIFIED Requirements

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

### Requirement: Smoke image sidecar

After a successful build the program SHALL record the image in `<cache>/mndz/overlay-manager/smoke/image.json`, with the image id, tag, recipe generator identity, stage3 digest, managed tree commit, the `dev-util/sccache` version found at overlay `HEAD` (or that none was found), build time, and last base check time. The last generated recipe SHALL be kept next to it.

#### Scenario: Sidecar after first build

- **WHEN** `smoke` builds the image on a host with no smoke image
- **THEN** `smoke/image.json` exists and records the image id and the stage3 digest it was built from

#### Scenario: sccache version recorded

- **WHEN** the overlay's `HEAD` has `dev-util/sccache-0.20.1.ebuild` and the image is built
- **THEN** `smoke/image.json` records `0.20.1` as the overlay sccache version

### Requirement: When the smoke image is built

`smoke`, and `update` when it needs the smoke image, SHALL build the image when no image is recorded, when the recorded image id no longer exists in Docker, when the recorded generator identity differs from the program's, when the base check finds a different stage3 digest, or when the `dev-util/sccache` version at overlay `HEAD` differs from the recorded one. Otherwise it SHALL reuse the recorded image. A changed managed tree commit alone, or any other overlay commit, SHALL NOT cause a build.

#### Scenario: Recorded image is reused

- **WHEN** the recorded image exists, its generator identity matches, and the base check is not due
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

