# smoke-environment Specification

## Purpose

Define the container each `smoke` run installs into: the tree snapshot and overlay it sees, the privileges it holds, how Portage is configured, and how the package under test and its dependencies are installed.

## Requirements

### Requirement: Per-command tree snapshot

Before the first run, `smoke`, and `update` when it needs gated runs, SHALL copy the managed Gentoo tree at its resolved commit, without git metadata, into a Docker image tagged `mndz-overlay-manager/smoke-tree:<run-id>`. Every smoke container of that command SHALL mount that image read-only at `/var/db/repos/gentoo`. All runs of one command SHALL therefore see the same tree commit, whatever happens to the managed tree meanwhile. For `update`, that commit SHALL be the one its Portage tools use in that run.

#### Scenario: Sync during a smoke command

- **WHEN** another command syncs the managed tree to a new commit while `smoke` is on its fifth run
- **THEN** the remaining smoke runs still see the commit the snapshot was taken from

#### Scenario: Snapshot is read-only

- **WHEN** a process in a smoke container writes under `/var/db/repos/gentoo`
- **THEN** the write fails

#### Scenario: One snapshot per update

- **WHEN** `update` gates three units
- **THEN** all their runs mount the same `smoke-tree:<run-id>` image

### Requirement: Tree snapshot is removed at exit

`smoke`, and `update` when it took a snapshot, SHALL delete its tree snapshot image when the command ends, whether it succeeded, failed, or was interrupted. At start, before taking a snapshot, the command SHALL delete snapshot images left by earlier commands whose process is no longer running. It SHALL NOT delete the snapshot of a command that is still running.

#### Scenario: Normal exit

- **WHEN** `smoke` finishes
- **THEN** no `mndz-overlay-manager/smoke-tree` image for that run id remains

#### Scenario: Leftover from a crash

- **WHEN** an earlier `smoke` was killed and left its snapshot image, and the operator runs `smoke` again
- **THEN** the leftover image is deleted before the new snapshot is created

#### Scenario: Concurrent smoke command

- **WHEN** a second `smoke` starts while the first is still running
- **THEN** the first command's snapshot image is not deleted

#### Scenario: Update running alongside smoke

- **WHEN** `update` takes a snapshot while a `smoke` command is running
- **THEN** the `smoke` command's snapshot image is not deleted

### Requirement: One fresh container per run

Each run SHALL use a new container created from the image of the run's smoke type (the smoke image for native runs, the prefix image for prefix runs) and SHALL remove it when the run ends, whatever the outcome. No state inside a container SHALL carry over to another run except the binary-package and dependency-distfiles volumes and the package's compile cache (see `smoke-compile-cache`). Containers SHALL carry the product and run labels used for materialize sessions and a name beginning `mndz-smoke-<run-id>-`.

#### Scenario: Failed run leaves no container

- **WHEN** a run fails in a check
- **THEN** its container no longer exists when the next run starts

#### Scenario: Previous install is not visible

- **WHEN** the run for `dev-util/beads-1.0.4` has finished and the run for `dev-util/beads-1.3.4` starts
- **THEN** no `dev-util/beads` version is installed in the new container before its emerge

#### Scenario: Compile cache carries over

- **WHEN** the run for `dev-util/beads-1.0.4` has finished and the run for `dev-util/beads-1.3.4` starts with the compile cache on
- **THEN** the new container sees the compile cache written by the earlier run

#### Scenario: Prefix run image

- **WHEN** a prefix run starts
- **THEN** its container is created from `mndz-overlay-manager/smoke-prefix:local`

### Requirement: Overlay is mounted read-only as it is

Each standalone `smoke` container SHALL mount the effective overlay worktree read-only at `/var/db/repos/mndz`. Each gated `update` container SHALL mount the unit's overlay snapshot, as specified by `update-smoke-gate`, read-only at that path. Every smoke container SHALL configure Portage with repository `gentoo` at `/var/db/repos/gentoo` and repository `mndz` with master `gentoo`. No smoke container SHALL receive the GitHub token, GPG agent, or SSH agent.

#### Scenario: Overlay eclass resolves

- **WHEN** a run installs an ebuild that inherits an overlay eclass
- **THEN** the eclass resolves from `/var/db/repos/mndz`

#### Scenario: Overlay cannot be written

- **WHEN** a process in the container writes under `/var/db/repos/mndz`
- **THEN** the write fails and the worktree on the host is unchanged

#### Scenario: Gated run sees the unit snapshot

- **WHEN** `update` gates unit A while unit B has uncommitted changes in the worktree
- **THEN** `/var/db/repos/mndz` in A's container shows B's package as at `HEAD`

### Requirement: Containers hold CAP_SYS_ADMIN and nothing more

Smoke containers SHALL be created with the `SYS_ADMIN` capability added to Docker's default set. They SHALL NOT be created privileged, SHALL NOT add any other capability, and SHALL NOT disable or replace the default seccomp profile.

#### Scenario: Create arguments

- **WHEN** `smoke` creates a container
- **THEN** the create request adds `SYS_ADMIN` and contains neither `--privileged` nor a `seccomp` security option

### Requirement: Sandbox probe before the first emerge

Before the first run, `smoke`, and `update` when it needs gated runs, SHALL verify that network, IPC, and PID namespaces can be created, once for each selected smoke type. The check SHALL run in a container from that type's image, created with the same privileges as a run container. When any cannot be created, `smoke` SHALL exit with status `1` before any emerge, and `update` SHALL act as specified by `update-smoke-gate` for unready gate prerequisites. The error SHALL state that Portage's sandboxes cannot be enforced on this host.

#### Scenario: Namespaces denied

- **WHEN** the host's Docker configuration denies namespace creation even with `SYS_ADMIN`
- **THEN** `smoke` exits with status `1` naming the sandbox requirement
- **AND** no emerge was run

#### Scenario: Namespaces denied during update

- **WHEN** `update` needs gated runs and namespace creation is denied
- **THEN** no unit is published or committed and `update` exits with status `1` naming the sandbox requirement

#### Scenario: Probe per type

- **WHEN** the operator runs `smoke --type all`
- **THEN** one probe runs in a native smoke image container and one in a prefix image container before any emerge

### Requirement: Portage sandboxes are on during smoke emerges

Both emerge steps of a run SHALL execute with `network-sandbox`, `ipc-sandbox`, `pid-sandbox`, `sandbox`, `usersandbox`, and `userpriv` in effect. `smoke` SHALL NOT disable any of them for any package.

#### Scenario: Build phase has no network

- **WHEN** the `src_compile` phase of the package under test tries to open a connection to the internet
- **THEN** the connection fails

### Requirement: Stable system with the overlay accepted

Each container SHALL use the image's stable keyword default and SHALL additionally accept testing keywords for every package from the `mndz` repository. It SHALL accept every license. Testing keywords for other Gentoo packages SHALL be accepted only as specified for the runtime cap, the Python slot, and a package's smoke definition. USE settings beyond the profile's SHALL come only from a package's smoke definition and from a languages-off run.

#### Scenario: Overlay dependency is installable

- **WHEN** the package under test depends on another overlay package that is `~amd64` only
- **THEN** the dependency resolves without further configuration

#### Scenario: Unlisted testing dependency fails

- **WHEN** the package under test requires a Gentoo package that is `~amd64` only, and nothing accepts it
- **THEN** the run fails in the dependencies step

### Requirement: Runtime is capped at the run's ceiling

The container SHALL mask versions above the full ceiling including revision for each runtime, covering both Rust providers and overlay bun-bin. It SHALL require the exact ceiling unless a compiler pin specifies an atom within the cap. Plain lanes SHALL add no runtime or dependency testing accepts. Tilde lanes SHALL restrict generated runtime accepts to the exact target. Overlay and explicit definition accepts remain in effect.

#### Scenario: Tilde lane installs the tilde ceiling

- **WHEN** the tilde-lane run of a Go package has ceiling `1.27.4` and `dev-lang/go-1.27.4` is `~amd64`
- **THEN** the run builds the package with `dev-lang/go-1.27.4`

#### Scenario: Plain lane does not see newer testing versions

- **WHEN** the plain-lane run has ceiling `1.26.11` and `dev-lang/go-1.27.4` exists in the tree
- **THEN** no `dev-lang/go` version above `1.26.11` is installed in that container

#### Scenario: Stable revision remains visible

- **WHEN** the plain Node.js ceiling is 26.13.1-r1
- **THEN** the mask permits that revision and excludes later revisions
- **AND** the lane grants no testing keyword to an older Gentoo Node.js or a testing-only dependency

#### Scenario: Compile pin below the ceiling

- **WHEN** opencode pins `~dev-lang/bun-bin-1.4.4` under ceiling 1.4.5
- **THEN** installed 1.4.4-r1 satisfies the pin and 1.4.5 alone fails it
- **AND** a pin above the cap cannot waive the cap

### Requirement: Python slot of a Uv or Pdm ebuild is accepted

For Uv and Pdm, the run SHALL use stable Python in the named slot when available. Only a testing-only slot SHALL receive automatic testing acceptance for that slot and narrow discovery of required dependency keywords. Verification SHALL require the named slot without imposing an exact Python version.

#### Scenario: Testing-only slot

- **WHEN** an ebuild names Python slot `3.14` and `dev-lang/python:3.14` is `~amd64` only
- **THEN** the dependencies step can install that slot

#### Scenario: Stable Python slot

- **WHEN** slot 3.13 has a stable interpreter as well as a newer testing release
- **THEN** smoke adds no Python testing accepts and requires an installed interpreter in slot 3.13

### Requirement: Dependencies are installed first

The first installing emerge step of a run SHALL install the dependencies of the package under test and not the package itself. Gentoo packages MAY be installed from the Gentoo binhost or from the smoke binary-package volume. A failure in this step SHALL be reported as stage `dependencies`, or as `container` when the container stopped as specified by `smoke-command`, and the package step SHALL NOT run.

#### Scenario: Dependency from the binhost

- **WHEN** a dependency has a binary package on the Gentoo binhost for the snapshot's tree
- **THEN** the dependencies step installs that binary package without compiling it

#### Scenario: Dependency failure is labeled

- **WHEN** a dependency fails to build
- **THEN** the run's result is `fail: dependencies`

### Requirement: Overlay packages are always built from source

Every package from the `mndz` repository, whether it is the package under test or a dependency, SHALL be built from its ebuild in the container. `smoke` SHALL NOT install an overlay package from a binary package and SHALL NOT store one in the binary-package volume.

#### Scenario: Overlay dependency edited in place

- **WHEN** an overlay dependency's ebuild was edited without a version change since the last smoke command
- **THEN** the dependencies step builds it from the edited ebuild

### Requirement: The package under test is built from source and fetched fresh

The second installing emerge SHALL build the exact ebuild under test from source by exact version in the `mndz` repository, with an empty distfiles directory dedicated to that step. Standalone `smoke` SHALL download every distfile during the run. Gated `update` SHALL deliver staged assets as specified by `update-smoke-gate` and download every other distfile. Failures SHALL be reported at stage `build`.

#### Scenario: Dead download URL

- **WHEN** a distfile of the package under test is no longer downloadable and an earlier smoke command had fetched it
- **THEN** the run fails in the package step

#### Scenario: Exact version

- **WHEN** the run is for `dev-util/beads-1.0.4` and `1.3.4` is also on disk
- **THEN** the installed version is `1.0.4`

#### Scenario: Standalone smoke has no fetch shim

- **WHEN** the operator runs `smoke hk`
- **THEN** every assets-repository distfile of the package under test is downloaded from GitHub

### Requirement: Smoke binary-package and distfiles volumes

Dependency binary packages of native runs SHALL be kept in the Docker volume `mndz-smoke-binpkgs`, and dependency distfiles of every smoke type in the Docker volume `mndz-smoke-distfiles`. Prefix runs keep binary packages as specified by `smoke-prefix-environment`. Both volumes SHALL persist across smoke commands. `smoke` SHALL NOT read or write the materialize image's build caches or the manager distfiles directory, and `eclean` SHALL NOT remove these volumes.

#### Scenario: Second command reuses a built dependency

- **WHEN** a Gentoo dependency was compiled during one native smoke command and is needed again in the next
- **THEN** the next command installs it from `mndz-smoke-binpkgs`

#### Scenario: Distfiles shared across types

- **WHEN** a native run downloaded a dependency distfile and a prefix run needs the same file
- **THEN** the prefix run reads it from `mndz-smoke-distfiles` without downloading it again

### Requirement: Network is attached only when needed

A container SHALL be attached to a network during its emerge steps and during the install of extra atoms named by the smoke definition. It SHALL be detached from every network before the first check. For a check that declares it needs the network, the container SHALL be attached for that check only and detached afterwards.

#### Scenario: Offline check

- **WHEN** a check that does not declare network runs a command that tries to reach the internet
- **THEN** the connection fails

#### Scenario: Network check

- **WHEN** a check declares network and the next check does not
- **THEN** the first can reach the internet and the second cannot

### Requirement: Compile cache volume is kept by eclean

`eclean` SHALL NOT remove or prune `mndz-smoke-compile-cache`. Removing a whole volume SHALL be a manual operator action.

#### Scenario: Eclean leaves the volume

- **WHEN** the operator runs `eclean`
- **THEN** `mndz-smoke-compile-cache` and its contents are unchanged

### Requirement: Per-run keyword discovery

Each tilde or testing-only Python run SHALL probe its expected runtime, pin or slot in its own configured container before installing dependencies. Only exact dependency versions required by that target may receive the host testing keyword. A non-installing probe SHALL preserve masks, licenses and USE settings. Unresolved or unrecognized proposals SHALL fail at `dependencies` before installation.

#### Scenario: Testing libraries needed by Node.js

- **WHEN** 26.15.0 needs testing simdjson 5.4.1 on amd64 and the package under test independently needs another testing library
- **THEN** the run accepts `=dev-libs/simdjson-5.4.1 ~amd64` and grants no exception for the unrelated library

#### Scenario: Clean probe

- **WHEN** the runtime resolves without additional keywords
- **THEN** installation proceeds without generated dependency exceptions

#### Scenario: Mixed proposal

- **WHEN** a probe requests both a keyword and a USE change
- **THEN** the run rejects the entire proposal and retains the probe log

### Requirement: Cargo provider selection

Cargo runs SHALL prefer rust-bin when eligible at the exact union ceiling. Only established provider absence or incompatibility during resolution permits fallback to eligible source Rust at that ceiling. Generated exceptions SHALL cover only the selected provider and its necessary dependencies. Probe errors and installation failures SHALL NOT trigger fallback.

#### Scenario: Both providers eligible

- **WHEN** both providers satisfy the ceiling and only source Rust needs testing LLVM
- **THEN** smoke selects rust-bin without granting LLVM an exception

#### Scenario: Binary incompatible

- **WHEN** the package requires a USE setting only source Rust supplies at the ceiling
- **THEN** smoke selects source Rust before installation and retains no binary-only exceptions

#### Scenario: Binary build fails

- **WHEN** installing the selected binary provider fails
- **THEN** the run fails at dependencies without trying source Rust

### Requirement: Installed runtime verification and evidence

Standalone smoke and update gates SHALL verify the expected installed atom in the run environment after dependency installation and before package build. Missing or mismatched installations and query errors SHALL fail at `dependencies` and prevent the build. Only an explicit packaging contract may excuse absence. Run logs SHALL include the target, probe output and duration when probed, applied accepts and observed versions when queried.

#### Scenario: Silent fallback in prefix

- **WHEN** the tilde prefix run expects Node.js 26.15.0 and finds only 26.13.1-r1
- **THEN** the failure summary identifies the lane, expected and observed versions and log
- **AND** an update gate with this failure prevents publication of the unit

#### Scenario: Missing runtime

- **WHEN** dependencies succeed but no required Go runtime is installed
- **THEN** the failure names the expected atom and reports absence without installing Go separately

#### Scenario: Verified installation

- **WHEN** the selected Cargo provider is installed at the exact union ceiling
- **THEN** the run logs the provider and full version and proceeds to the package build

### Requirement: Languages-off runs disable every language flag

A run with languages off SHALL disable every `l10n_*` flag of the package under test through a `package.use` line that names only that package. It SHALL NOT change the language flags of any other package. All other USE settings SHALL be those of the same run with all languages.

#### Scenario: Flags that default to on

- **WHEN** `media-gfx/photocraft` is built with languages off and its 36 language flags default to on
- **THEN** Portage builds it with none of them enabled

#### Scenario: Dependencies are unaffected

- **WHEN** a dependency of the package under test has `l10n_*` flags
- **THEN** its flags are the same as in a run with all languages
