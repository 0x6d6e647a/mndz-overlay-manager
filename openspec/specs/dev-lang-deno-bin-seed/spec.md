# dev-lang-deno-bin-seed Specification

## Purpose

Overlay package truth for `dev-lang/deno-bin`: the prebuilt Deno binary, its shell completions, the update notice, and how it starts and stays installed in a Gentoo Prefix.

## Requirements

### Requirement: Deno package identity

The overlay SHALL ship `dev-lang/deno-bin` as a prebuilt package that installs the upstream `deno` binary at `/usr/bin/deno`. `KEYWORDS` SHALL be `-* ~amd64 ~arm64`, `LICENSE` SHALL be `MIT`, and `SRC_URI` SHALL name the upstream `x86_64-unknown-linux-gnu` and `aarch64-unknown-linux-gnu` release archives with `${PV}` in the distfile name.

#### Scenario: Installed command

- **WHEN** the package is installed
- **THEN** `/usr/bin/deno` exists and `deno --version` reports the package PV

#### Scenario: Distfile names carry the version

- **WHEN** the ebuild `SRC_URI` is inspected
- **THEN** the amd64 archive is renamed to `deno-bin-${PV}-amd64.zip` and the arm64 archive to `deno-bin-${PV}-arm64.zip`

### Requirement: Prefix deno uses the prefix loader before the build runs it

In a Gentoo Prefix, `deno` SHALL name the same interpreter as the prefix's `bash` before any build phase runs it, so completions generate in a prefix. Native installs SHALL keep upstream's interpreter. patchelf SHALL be a build dependency only with `USE=prefix`.

#### Scenario: Completions in a prefix on an older host

- **WHEN** the package is built with `USE=bash-completion` in a Gentoo Prefix whose host glibc is older than deno requires
- **THEN** the build generates the bash completion and installs it
- **AND** the installed `deno` names the prefix's loader and `deno --version` exits `0`

#### Scenario: Native install is untouched

- **WHEN** the package is installed natively
- **THEN** `/usr/bin/deno` names upstream's interpreter
- **AND** `dev-util/patchelf` is a build dependency only with `USE=prefix`

### Requirement: Update notice is off

The package SHALL set `DENO_NO_UPDATE_CHECK=1` for login shells through an env.d file, in native and prefix installs alike, so `deno run` and `deno serve` do not query for or announce new releases.

#### Scenario: Login shell has the setting

- **WHEN** the package is installed and a login shell starts
- **THEN** `DENO_NO_UPDATE_CHECK` is `1` in that shell's environment

### Requirement: Prefix deno refuses to upgrade itself

In a Gentoo Prefix, `/usr/bin/deno` SHALL be installed with mode `0555`, so `deno upgrade` stops before downloading with a write-permission error and the Portage-installed binary stays in place. Native installs SHALL keep mode `0755`.

#### Scenario: Upgrade attempt in a prefix

- **WHEN** the prefix owner runs `deno upgrade` against an installed prefix `deno`
- **THEN** deno reports that it has no write permission to `${EPREFIX}/usr/bin/deno`
- **AND** the installed binary is unchanged and still names the prefix's loader

#### Scenario: Native mode

- **WHEN** the package is installed natively
- **THEN** `/usr/bin/deno` has mode `0755`

### Requirement: Prefix notes name what the package cannot fix

In a Gentoo Prefix, `pkg_postinst` SHALL elog that `deno compile` output uses the host loader and can be pointed at a patched base with `DENORT_BIN`, and that `deno upgrade pr` and `--branch` bypass the upgrade guard. Native installs SHALL NOT print these notes.

#### Scenario: Prefix install prints the notes

- **WHEN** the package is merged in a Gentoo Prefix
- **THEN** the merge log names `deno compile`, `DENORT_BIN`, and `deno upgrade`

#### Scenario: Native install stays quiet

- **WHEN** the package is merged natively
- **THEN** the merge log has none of these notes

### Requirement: Prebuilt package has no test phase

The ebuild SHALL NOT define `src_test` and SHALL NOT add `test` to `IUSE`. `QA_PREBUILT` SHALL cover the installed binary.

#### Scenario: No test USE

- **WHEN** the ebuild is inspected
- **THEN** it has no `src_test` and `IUSE` does not include `test`
