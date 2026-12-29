# Spec Delta

## MODIFIED Requirements

### Requirement: BunCache assets hold the Linux packages of every CPU

For `DepsAndAssets Bun` packages that use **BunCache** packaging, the packed `bun-cache/` SHALL contain the lockfile's Linux packages for every CPU, not only those for the machine that builds the asset.

#### Scenario: One asset serves amd64 and arm64

- **WHEN** bun cache construction runs on an amd64 host for `ralph-tui` at PV `0.12.0`, whose lockfile has `@opentui/core-linux-x64` and `@opentui/core-linux-arm64`
- **THEN** the packed `bun-cache/` contains the native library of both packages

#### Scenario: Other operating systems are left out

- **WHEN** the same lockfile also has macOS and Windows packages
- **THEN** the packed `bun-cache/` does not contain their native libraries

## ADDED Requirements

### Requirement: Opencode asset serves amd64 and arm64

The `dev-util/opencode` deps asset SHALL contain the lockfile's Linux packages for amd64 and arm64, whichever machine builds the asset, and no packages that are only for another CPU or operating system. The source and the asset together SHALL be enough to build the program on either architecture without network access.

#### Scenario: Asset built on amd64

- **WHEN** full-path materialization runs on an amd64 host for a PV whose lockfile has `@opencode/pty-linux-x64-gnu` and `@opencode/pty-linux-arm64-gnu`
- **THEN** the asset contains both packages

#### Scenario: Offline build on arm64

- **WHEN** the ebuild's compile command runs on arm64 without network, with only the source and the asset
- **THEN** it builds an arm64 `opencode`

#### Scenario: Other processors are left out

- **WHEN** the lockfile also has `@parcel/watcher-linux-arm-glibc` and `@parcel/watcher-darwin-arm64`
- **THEN** the asset contains neither

### Requirement: Opencode asset holds only the packages of its compile folder

The `dev-util/opencode` deps asset SHALL contain the packages that the repository root and the donor ebuild's compile working directory depend on, directly or through other packages and workspace folders. Packages that only other workspace folders need SHALL be left out. The compile working directory SHALL be checked in the clone before any package is installed.

#### Scenario: Package of another folder

- **WHEN** the donor ebuild compiles in `packages/cli` and only `packages/desktop` depends on a package
- **THEN** the asset does not contain that package

#### Scenario: Donor ebuild names another folder

- **WHEN** the donor ebuild's `src_compile` changes to `packages/app`
- **THEN** the asset contains the packages that `packages/app` depends on

#### Scenario: Missing folder

- **WHEN** the clone has no `packages/cli` and the donor ebuild compiles there
- **THEN** the PV hard-fails before any package is installed, and the error names `packages/cli`

### Requirement: Opencode's arm64 program is built before packing

After installing the packages and before packing them, full-path materialization of `dev-util/opencode` SHALL build the arm64 program from them in the materialize container, on any host. If the build fails or does not produce an arm64 program, the PV SHALL hard-fail before packing, and the error SHALL say that the arm64 build failed and include the end of its output. The built program SHALL NOT be run, packed, or published.

#### Scenario: arm64 files are missing

- **WHEN** the installed packages lack `@opencode/pty-linux-arm64-gnu`
- **THEN** the PV hard-fails with an error that says the arm64 build failed and names that package
- **AND** no archive is packed and nothing is published

#### Scenario: Build produces no arm64 program

- **WHEN** the build exits `0` but its output folder has no arm64 executable
- **THEN** the PV hard-fails before packing

#### Scenario: Build succeeds

- **WHEN** the arm64 build succeeds
- **THEN** the archive holds the same files as it would without the check

#### Scenario: Reused release

- **WHEN** a PV uses the reuse path
- **THEN** no arm64 build runs
