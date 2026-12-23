# smoke-prefix-environment Specification

## Purpose

Define how a `prefix` smoke run installs and checks an overlay package inside the CentOS 7 Gentoo Prefix: who runs Portage, which sandboxes apply, which volumes it uses, and how checks find the installed files.

## Requirements

### Requirement: Prefix runs follow the native run contract

A prefix run SHALL follow every requirement of `smoke-environment` except where this capability states otherwise. That covers the tree snapshot, the overlay mount, one fresh container per run, the dependencies and package steps, building overlay packages from source, fetching fresh, network attachment, keyword and license acceptance, the runtime cap, and the Python slot. Paths under `/var/db/repos` SHALL be mounted at the same paths and configured as the prefix's repositories.

#### Scenario: Runtime cap in prefix

- **WHEN** the plain-lane prefix run of a Go package has ceiling `1.26.11`
- **THEN** no `dev-lang/go` version above `1.26.11` is installed in the prefix

#### Scenario: Overlay is read-only

- **WHEN** a process in a prefix run container writes under `/var/db/repos/mndz`
- **THEN** the write fails

### Requirement: Portage runs as the prefix owner

Both emerge steps of a prefix run SHALL execute as the unprivileged user that owns the prefix, inside the prefix's environment. No emerge step of a prefix run SHALL run as root.

#### Scenario: Emerge user

- **WHEN** the dependencies step of a prefix run executes
- **THEN** its emerge process runs with the prefix owner's uid, which is not `0`

### Requirement: Prefix containers hold the native privileges

Prefix run containers and the prefix sandbox probe SHALL be created with exactly the privileges `smoke-environment` specifies for native containers: `SYS_ADMIN` added to Docker's default set, not privileged, with the default seccomp profile.

#### Scenario: Create arguments

- **WHEN** `smoke` creates a prefix run container
- **THEN** the create request adds `SYS_ADMIN` and contains neither `--privileged` nor a `seccomp` security option

### Requirement: Prefix sandboxes during emerges

Both emerge steps of a prefix run SHALL execute with `network-sandbox`, `ipc-sandbox`, and `pid-sandbox` in effect, and with Portage's `sandbox` feature turned off, as in a stock RAP Gentoo Prefix. The run's Portage configuration SHALL turn `sandbox` off explicitly, so it stays off whatever the prefix image's own configuration sets. `userpriv` and `usersandbox` do not apply to an unprivileged prefix owner and SHALL NOT be required. `smoke` SHALL NOT disable a required sandbox for any package.

#### Scenario: Build phase has no network in prefix

- **WHEN** the `src_compile` phase of a prefix run tries to open a connection to the internet
- **THEN** the connection fails

#### Scenario: No sandbox preload in prefix

- **WHEN** a host program, such as the host's `/usr/bin/env` reached through a `#!/usr/bin/env` line, runs during a prefix emerge
- **THEN** it prints no `ld.so` warning about `libsandbox.so` from `LD_PRELOAD`

#### Scenario: Strict stderr check in a Gentoo dependency

- **WHEN** a prefix run of `dev-util/cargo-update` needs `gnome-base/librsvg` from the Gentoo tree, whose configure fails on any stderr from its rustc query
- **THEN** librsvg configures and builds without an overlay copy or a patch

### Requirement: Prefix sandbox probe

Before the first prefix run, `smoke`, and `update` when it needs gated runs, SHALL verify in a container from the prefix image, created with run privileges, that network, IPC, and PID namespaces can be created by the prefix owner. A failure SHALL be handled as the native sandbox probe failure, naming the prefix type.

#### Scenario: Namespaces denied for the prefix owner

- **WHEN** the prefix owner cannot create a network namespace in the probe container
- **THEN** `smoke --type prefix` exits with status `1` naming the prefix sandbox requirement before any emerge

### Requirement: Prefix binary-package volume

Dependency binary packages of prefix runs SHALL be kept in the Docker volume `mndz-smoke-prefix-binpkgs`, separated per prefix toolchain as specified by `smoke-prefix-image`. Prefix runs SHALL NOT read or write `mndz-smoke-binpkgs`, and native runs SHALL NOT read or write `mndz-smoke-prefix-binpkgs`. Prefix runs SHALL share `mndz-smoke-distfiles` with native runs. `eclean` SHALL NOT remove these volumes.

#### Scenario: Dependency compiled once per toolchain

- **WHEN** a Gentoo dependency was compiled during one prefix run and is needed in a later prefix run with the same prefix toolchain
- **THEN** the later run installs it from `mndz-smoke-prefix-binpkgs`

#### Scenario: No cross-type binaries

- **WHEN** a native run built a dependency binary package
- **THEN** no prefix run installs that binary package

### Requirement: Check paths resolve under EPREFIX

In a prefix run, absolute paths named by a smoke definition's checks, extra file expectations, and commands SHALL be resolved under the prefix's `EPREFIX`. Check commands SHALL run with the prefix's environment, so a program name resolves from the prefix's `PATH`.

#### Scenario: File expectation

- **WHEN** a definition expects `/usr/share/craft-fonts/fonts` to exist and the prefix run checks it
- **THEN** the check looks for `$EPREFIX/usr/share/craft-fonts/fonts`

#### Scenario: Program on PATH

- **WHEN** a version check runs `crush --version` in a prefix run
- **THEN** the `crush` under `$EPREFIX/usr/bin` runs

### Requirement: Prefix checks run as a separate user

Checks of a prefix run SHALL run as a check user other than the prefix owner. The definition's check groups SHALL be created on the container's host system when the prefix did not create them, and the check user SHALL join them.

#### Scenario: Check group in prefix

- **WHEN** a definition's check groups name a group that does not exist on the container's host system and the prefix run reaches its checks
- **THEN** the check user is a member of a group with that name

### Requirement: Definitions can declare prefix unsupported

A smoke definition SHALL be able to declare its package unsupported in prefix with a non-empty reason. Each prefix run of such a package SHALL NOT create a container and SHALL produce the outcome `skip: prefix unsupported: <reason>`. Packages without a declaration SHALL run in prefix.

#### Scenario: GUI binary package

- **WHEN** a package's definition declares prefix unsupported with reason `hardcodes /opt`
- **THEN** its prefix result line ends with `skip: prefix unsupported: hardcodes /opt`
- **AND** no prefix container is created for it

### Requirement: Prefix compile caches inside the prefix

Prefix runs SHALL use the ccache and sccache installed in the prefix image for the compile cache behavior that `smoke-compile-cache` specifies, with the package's shared Go and Rust results and the prefix's private part of `mndz-smoke-compile-cache`.

#### Scenario: C compile cached in prefix

- **WHEN** a C package is prefix-smoke-built twice with the compile cache on
- **THEN** the second build's compiles are ccache hits stored in the prefix's private part of `mndz-smoke-compile-cache`

#### Scenario: Rust results from a native run

- **WHEN** a Cargo package was native-smoke-built and is then prefix-smoke-built with the same Rust version
- **THEN** the prefix build's cacheable Rust compiles are sccache hits

### Requirement: Prefix builds use the profile's compiler flags

Prefix runs SHALL build with the C and C++ optimization flags of the prefix's Gentoo profile, each given once, although the prefix bootstrap's `make.conf` appends the same flags again. This SHALL hold with and without the compile cache.

#### Scenario: C compile in a prefix run

- **WHEN** a prefix run compiles a C file with the prefix's default flags
- **THEN** the compiler command line contains `-O2 -pipe` once

#### Scenario: Run without a compile cache

- **WHEN** the operator runs `smoke --type prefix --no-compile-cache crush`
- **THEN** its C compiles use the same flags as with the compile cache
