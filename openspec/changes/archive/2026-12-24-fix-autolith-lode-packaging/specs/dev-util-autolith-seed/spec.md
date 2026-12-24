# Spec Delta

## ADDED Requirements

### Requirement: Image builds leave the source tree clean

The package SHALL fail to build when, after both cores are built, the source tree they were built from differs from the committed payload. The failure SHALL name each changed or untracked file. The dependency tree under `.qlot/` is not part of the payload and SHALL NOT count.

#### Scenario: Builder writes a file into the source tree

- **WHEN** an image build leaves an untracked file or changes a committed file in the source tree
- **THEN** the build fails before the install phase with a message that names the file

#### Scenario: Builder leaves the tree alone

- **WHEN** both cores build and the source tree still matches the committed payload
- **THEN** the build continues to the install phase

### Requirement: Installed package activates lodes

From 0.79.0, the installed active core SHALL activate every lode packaged under the share's `lodes/`, and a user-written lode that depends on Autolith. It SHALL do so without reloading or recompiling systems already in the image, and without reading the Portage build directory.

#### Scenario: Packaged lode

- **WHEN** an unprivileged user declares `autolith-lsp` with the installed share as its `:file` source and activates it
- **THEN** the lode becomes active

#### Scenario: User-written lode

- **WHEN** an unprivileged user declares a lode of their own whose system depends on `autolith`, and activates it
- **THEN** the lode becomes active

#### Scenario: Build directory is gone

- **WHEN** Portage has deleted the package's build directory
- **THEN** packaged and user-written lodes still activate

#### Scenario: Gentoo Prefix install

- **WHEN** the package is installed in a prefix at `/home/prefix/gentoo` and a lode is declared with `/home/prefix/gentoo/usr/share/autolith/` as its source
- **THEN** the lode becomes active

### Requirement: Upgrade message explains packaged lodes

When a version that ships `lodes/` replaces a version below 0.79.0, the package SHALL print a post-install message. The message SHALL say that the language server, debugger, structural editing and Emacs tools must now be declared, and SHALL give a declaration with the installed share path. It SHALL suggest the optional Emacs packages that are not installed, and name `ast-grep` as the structural lode's requirement.

#### Scenario: Upgrade from a version with built-in tools

- **WHEN** 0.79.0 replaces 0.78.0
- **THEN** the message shows a `declare-lode` form with `/usr/share/autolith/` under the install's `EPREFIX`

#### Scenario: Upgrade between versions with lodes

- **WHEN** a later version replaces 0.79.0
- **THEN** the message is not printed

#### Scenario: Version without lodes

- **WHEN** the installed version ships no `lodes/` directory
- **THEN** the message is not printed

#### Scenario: No USE flags for lodes

- **WHEN** the ebuild is inspected
- **THEN** it declares no USE flag that selects a lode

### Requirement: Post-install probe checks the active core

When the package is installed into the running system, it SHALL probe the installed active core against the installed share. A failed probe SHALL print a warning that says to re-emerge the package, and SHALL NOT fail the install. An install into another root SHALL NOT run the probe.

#### Scenario: Healthy install

- **WHEN** the package is installed from source or from a binary package, and the active core matches the share
- **THEN** the probe runs and prints no warning

#### Scenario: Broken active core

- **WHEN** the installed active core cannot start or does not match the share
- **THEN** the install finishes with a warning that says to re-emerge `dev-util/autolith`

#### Scenario: Install into another root

- **WHEN** the package is installed with `ROOT` set to another directory
- **THEN** the probe does not run

## MODIFIED Requirements

### Requirement: Installed share omits packaging and compile-only trees

The share SHALL contain every file of the release except the packaging and compile-only files that the ebuild names for removal. It SHALL contain upstream `docs/` and `lodes/` exactly as the release ships them. `script/bootstrap` SHALL be a tracked Gentoo stub. The release's `tests/` tree SHALL NOT be installed, whatever the `test` USE flag, and `src_test` SHALL remain an offline load/version check.

#### Scenario: Runtime docs and build-only files

- **WHEN** Portage stages the package
- **THEN** share includes the release's whole `docs/` tree, including prompt templates, agent reference files, release notes and screenshots
- **AND** it omits `flake.lock`, `nix/`, `bin/autolith-release`, `script/install`, `script/qlot-install.lisp`, `script/build-fff`, `script/build-fff.lisp`, `sbcl-source.sha256`, `native/fff/`, `AGENTS.md`, `AUTOLITH.org`, `Formula/`, `justfile`, and `release/`

#### Scenario: New upstream doc is installed

- **WHEN** a release adds a file under `docs/` that the runtime reads, such as `docs/annealing-prompt.org`
- **THEN** share includes that file without an ebuild change

#### Scenario: New upstream directory is installed

- **WHEN** a release adds a top-level directory that the ebuild does not name for removal
- **THEN** share includes that directory without an ebuild change
- **AND** its files are part of the packaged Git commit, so the image does not record dirty source

#### Scenario: Lode test files are installed

- **WHEN** a release ships test files under `lodes/`, which upstream hashes as image inputs
- **THEN** share includes them

#### Scenario: Packaging trees are absent after emerge

- **WHEN** the package is emerged
- **THEN** `/usr/share/autolith/tests` does not exist
- **AND** `/usr/share/autolith/server` does not exist
- **AND** `/usr/share/autolith/flake.nix` does not exist
- **AND** `/usr/share/autolith/.github` does not exist

#### Scenario: Gentoo bootstrap guidance

- **WHEN** the packaged `script/bootstrap` is invoked
- **THEN** it exits nonzero and directs the operator to re-emerge `dev-util/autolith` without contacting the network
