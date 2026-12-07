# smoke-prefix-image Specification

## Purpose

Provide a CentOS 7 image holding a Gentoo Prefix (RAP) that `prefix` smoke runs start from, built reproducibly from a pinned and patched bootstrap script and kept current with the managed tree.

## Requirements

### Requirement: Prefix smoke image identity

Prefix smoke containers, including the prefix runs of `update` gates, SHALL start from the image tagged `mndz-overlay-manager/smoke-prefix:local`. `MNDZ_MATERIALIZE_IMAGE` SHALL NOT affect them. `update` SHALL build or use the prefix image only when at least one unit needs work. `outdated` and `gencache` SHALL NOT build or use it.

#### Scenario: smoke native only

- **WHEN** the operator runs `smoke --type native` on a host with no prefix image
- **THEN** no prefix image is built

#### Scenario: update with work

- **WHEN** the operator runs `update` with a package needing work and no prefix image exists
- **THEN** the prefix image is built before that unit's first prefix run

### Requirement: Prefix image base and profile

The prefix image SHALL start from the official `centos:7` image for the host architecture, pinned by digest. It SHALL contain a RAP Gentoo Prefix owned by an unprivileged user, using the profile `default/linux/<arch>/23.0/no-multilib/prefix/kernel-3.2+`, selected explicitly. The prefix SHALL use its own glibc and toolchain and SHALL NOT link against the host's glibc.

#### Scenario: Profile

- **WHEN** a container from the prefix image reads the prefix's `make.profile` link
- **THEN** it names the `prefix/kernel-3.2+` profile for the host architecture

#### Scenario: Own loader

- **WHEN** a C++ program is compiled with the prefix's `g++` in a container from the prefix image
- **THEN** it runs, and its program interpreter lies under the prefix's `EPREFIX`

### Requirement: Supported host architectures for prefix

The prefix image SHALL be supported on a host architecture only when the managed tree has a `kernel-3.2+` RAP prefix profile for it and an official `centos:7` image exists for it. On any other architecture, ensuring the prefix image SHALL fail with an error naming the architecture.

#### Scenario: Unsupported architecture

- **WHEN** the host architecture has no `centos:7` image or no RAP `kernel-3.2+` profile
- **THEN** ensuring the prefix image fails with an error naming that architecture
- **AND** no `docker build` runs

### Requirement: CentOS packages come from several archive mirrors

Every CentOS 7 and EPEL 7 repository the recipe uses SHALL list several archive mirrors serving the frozen release, so that one mirror being unavailable does not fail the build.

#### Scenario: One mirror refuses repository metadata

- **WHEN** the first listed mirror returns HTTP 403 for a repository's metadata during an image build
- **THEN** the package install obtains the metadata from another listed mirror and the build continues

### Requirement: Bootstrap script is pinned and patched

The recipe SHALL obtain `bootstrap-prefix.sh` from a pinned upstream commit and SHALL verify its sha256 before running it. A mismatch SHALL fail the build. The recipe SHALL apply the program's local patch series to the verified script. A patch that does not apply SHALL fail the build.

#### Scenario: Hash mismatch

- **WHEN** the fetched script's sha256 differs from the pinned one
- **THEN** the prefix image build fails naming the hash mismatch
- **AND** the script is not run

#### Scenario: Pin and patches are recorded

- **WHEN** the prefix image is built
- **THEN** its sidecar records the pinned commit, the script sha256, and an identity of the patch series

### Requirement: Prefix image has a bootstrap layer and a refresh layer

The prefix image SHALL be built as a bootstrap layer and a refresh layer on top of it. The bootstrap layer holds the bootstrapped prefix. The refresh layer SHALL run `emerge --update --deep --newuse @world` inside the prefix against the managed tree, then install `dev-util/ccache` and the sccache binary inside the prefix. It SHALL also compile the prefix `C.UTF-8` locale. Rebuilding only the refresh layer SHALL NOT re-run the bootstrap.

#### Scenario: Refresh without bootstrap

- **WHEN** the refresh layer is rebuilt and the bootstrap identity is unchanged
- **THEN** `bootstrap-prefix.sh` does not run

#### Scenario: UTF-8 locale in the prefix

- **WHEN** a prefix run starts from a refreshed prefix image
- **THEN** the prefix's `locale charmap` under `LC_ALL=C.UTF-8` prints `UTF-8`

### Requirement: When the prefix bootstrap runs

`smoke` and `update` SHALL rebuild the bootstrap layer only when no bootstrap is recorded, when the recorded image no longer exists in Docker, when the bootstrap identity differs from the recorded one, or when the operator passes `--reset-prefix-image`. The identity covers the pinned commit, script hash, patch series, base digest, and generator version. A failed refresh SHALL NOT trigger a bootstrap.

#### Scenario: Tree moved

- **WHEN** only the managed tree commit differs from the sidecar
- **THEN** the bootstrap layer is not rebuilt

#### Scenario: Pin bumped

- **WHEN** the program's pinned bootstrap commit differs from the recorded one
- **THEN** the bootstrap layer is rebuilt before any prefix run

#### Scenario: Reset

- **WHEN** the operator runs `smoke --type prefix --reset-prefix-image`
- **THEN** the bootstrap layer is rebuilt even though its identity matches

### Requirement: When the prefix refresh layer runs

The refresh layer SHALL be rebuilt when the bootstrap layer was rebuilt, when `smoke-image-refresh-interval` has passed since the last refresh, when the refresh generator identity differs, or when the `dev-util/sccache` version at overlay `HEAD` differs from the recorded one. Otherwise the recorded image SHALL be reused. A changed tree commit alone SHALL NOT cause a refresh.

#### Scenario: Interval passed

- **WHEN** `smoke-image-refresh-interval` is `7d` and the last refresh was eight days ago
- **THEN** the refresh layer is rebuilt against the current managed tree before any prefix run

#### Scenario: Within the interval

- **WHEN** the last refresh was two days ago and nothing else changed
- **THEN** `smoke` does not run `docker build` for the prefix image

### Requirement: A failed refresh suggests a reset

When building the refresh layer fails, ensuring the prefix image SHALL fail with an error naming the refresh as the cause and suggesting `smoke --type prefix --reset-prefix-image`. The previous prefix image SHALL be kept.

#### Scenario: World update fails

- **WHEN** `emerge -uDN @world` fails while rebuilding the refresh layer
- **THEN** the error names the refresh failure and mentions `--reset-prefix-image`
- **AND** the previously recorded prefix image still exists

### Requirement: Bootstrap uses a compile cache in every stage

Bootstrap builds SHALL cache C and C++ compiles with ccache in every bootstrap stage, in a build cache used only by the prefix bootstrap. A changed compiler binary SHALL be detected by its content. The cache SHALL survive bootstrap rebuilds.

#### Scenario: Second bootstrap

- **WHEN** the bootstrap layer is rebuilt with the same pin and patches after an earlier successful bootstrap
- **THEN** most of the second bootstrap's compiles are cache hits

### Requirement: Prefix build caches survive Docker's build-cache garbage collection

The bootstrap's compile cache and the prefix binary packages SHALL be kept durably under `<cache>/mndz/overlay-manager/smoke/prefix/caches/`, outside Docker's build cache.

- **Seeding:** every bootstrap and refresh build SHALL seed its build caches from that copy without overwriting entries the build caches still hold.
- **Copying back:** after every bootstrap, including a failed one, and after every refresh, the build caches SHALL be copied back.
- **Failed or empty copy:** a copy that fails or comes back empty SHALL keep the previous durable copy and log a warning. It SHALL NOT fail the image build.

#### Scenario: Cache evicted by Docker

- **WHEN** Docker's garbage collector has removed the build caches since the last bootstrap and the bootstrap runs again
- **THEN** it starts with the compile cache and binary packages from the durable copy

#### Scenario: Empty export

- **WHEN** copying the binary packages back yields an empty store
- **THEN** the previous durable copy stays and a warning is logged

### Requirement: Bootstrap compile cache leaves no trace in the image

The bootstrap compile cache tooling SHALL NOT remain in the prefix image. After the bootstrap, the host's compiler files SHALL be the CentOS packages' own, no ccache binary built for the bootstrap SHALL remain, and no ccache link created for the bootstrap SHALL remain in the prefix. The static libraries needed to build that ccache SHALL NOT be installed in the image.

#### Scenario: Stock host compiler

- **WHEN** `rpm -V gcc gcc-c++` runs in a container from the prefix image
- **THEN** it reports no modified files

#### Scenario: No bootstrap ccache links

- **WHEN** the prefix image is built
- **THEN** no ccache link in the prefix points outside the prefix

### Requirement: Prefix binary packages are stored per toolchain

Binary packages built for the prefix, by the image build or by prefix runs, SHALL be stored per prefix toolchain, keyed by the prefix glibc version and gcc major version, and SHALL be reused only by a prefix with the same key. Stores for keys no longer in use SHALL be pruned, keeping the most recently used other key.

#### Scenario: Toolchain unchanged by a bump

- **WHEN** a bootstrap rebuild keeps glibc 2.43 and gcc 16
- **THEN** the rebuilt prefix reuses the binary packages stored for glibc 2.43 and gcc 16

#### Scenario: glibc changes

- **WHEN** a bootstrap rebuild moves the prefix to glibc 2.44
- **THEN** no binary package built against glibc 2.43 is installed into it

### Requirement: Bootstrap stores packages only from its final toolchain

During the bootstrap, binary packages SHALL be written and reused only in stage 3's final `@system` and `@world` passes, which run after the final toolchain is installed. Packages built earlier in the bootstrap SHALL NOT be stored.

#### Scenario: Final passes fill the store

- **WHEN** a bootstrap from scratch finishes
- **THEN** the packages that the final `@system` pass built exist in the store under the toolchain key

#### Scenario: Stage-2-toolchain package not stored

- **WHEN** stage 3's first pass builds perl with the stage-2 toolchain
- **THEN** no binary package of that build exists in the store afterwards

### Requirement: Prefix image carries sccache inside the prefix

The prefix image SHALL contain an sccache binary of version 0.20.0 or later and a rustc wrapper under `$EPREFIX/opt/mndz-compile/bin/`, built inside the prefix from the overlay's committed `HEAD` together with the managed tree, preferring the higher version. A failure to build it SHALL fail the prefix image build.

#### Scenario: sccache runs in the prefix

- **WHEN** the prefix image is built
- **THEN** `$EPREFIX/opt/mndz-compile/bin/sccache --version` succeeds in a container from it

### Requirement: Prefix image sidecar

After a successful build the program SHALL record the prefix image in `<cache>/mndz/overlay-manager/smoke/prefix-image.json`. The record SHALL include:
- image id and tag;
- generator identities;
- the bootstrap identity's parts;
- the prefix glibc and gcc versions;
- managed tree commit;
- overlay sccache version;
- bootstrap and refresh times;
- the stale-pin check state.

The last generated recipe SHALL be kept next to it.

#### Scenario: Sidecar after first build

- **WHEN** the prefix image is built on a host with none
- **THEN** `smoke/prefix-image.json` exists and records the pinned bootstrap commit and the prefix glibc version

### Requirement: Prefix image failures stop the command

A failed prefix image build, or an unsupported host architecture, SHALL make `smoke` exit with status `1` before any prefix run when the prefix type is selected. In `update` the same failures SHALL be treated as unready gate prerequisites.

#### Scenario: Build fails in smoke

- **WHEN** the prefix bootstrap fails during `smoke --type all`
- **THEN** `smoke` exits with status `1` naming the cause, and no run is performed

### Requirement: Previous prefix image is removed

After a successful build that replaces a recorded prefix image, the program SHALL remove the previous prefix image when no container uses it. It SHALL NOT remove the native smoke image or the materialize image, or prune build caches.

#### Scenario: Refresh leaves one prefix image

- **WHEN** the refresh layer is rebuilt
- **THEN** the previous prefix image id no longer exists in Docker

### Requirement: Stale bootstrap pin check

Whenever `smoke` or `update` ensures the prefix image and `materialize-base-check-interval` has passed since the last check, the program SHALL ask GitHub's commits API for the newest upstream commit touching the bootstrap script. `update` SHALL authenticate with its token; `smoke` SHALL NOT. The pin SHALL be stale when that commit differs from the pin and is at least 14 days old.

#### Scenario: Smoke checks without a token

- **WHEN** the check is due and no GitHub token is configured
- **THEN** `smoke` performs the check unauthenticated and does not fail for lack of a token

#### Scenario: Recent upstream commit

- **WHEN** upstream's newest commit touching the script differs from the pin and is 5 days old
- **THEN** the pin is not reported as stale

### Requirement: Stale pin warning repeats every run

While the recorded check result is stale, every `smoke` or `update` that ensures the prefix image SHALL log a warning naming the pinned commit and the newer upstream commit, without another request. The warning SHALL NOT change the exit status. A failed check request SHALL log a warning, keep the previous result, and leave the check due.

#### Scenario: Warning without a request

- **WHEN** the last check found the pin stale and the interval has not passed
- **THEN** `smoke --type prefix` logs the stale-pin warning without contacting GitHub

#### Scenario: GitHub unreachable

- **WHEN** the check is due and the request fails
- **THEN** the program logs a warning, continues, and performs the check on the next command
