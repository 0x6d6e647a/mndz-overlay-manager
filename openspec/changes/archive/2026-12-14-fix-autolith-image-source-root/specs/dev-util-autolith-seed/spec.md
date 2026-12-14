# Spec Delta

## ADDED Requirements

### Requirement: Active image records the live share root

When the image format records the source root an image was built from, the installed active core SHALL record the live share dest (`${EPREFIX}/usr/share/autolith`), not Portage `${S}`. Its own probe SHALL therefore pass against the installed share. Image checks during the build SHALL still pass against `${S}`. Images whose format records no source root SHALL be unchanged.

#### Scenario: Native install passes its own probe

- **WHEN** a version whose image records its source root is emerged natively
- **AND** the installed active core is probed with `/usr/share/autolith/` as its source root
- **THEN** the probe reports a valid record whose source root is `/usr/share/autolith/`
- **AND** the probe does not report that the image does not match the source

#### Scenario: Prefix install passes its own probe

- **WHEN** such a version is emerged in a prefix at `/home/prefix/gentoo`
- **THEN** the installed active core records `/home/prefix/gentoo/usr/share/autolith/` and passes its probe against that directory

#### Scenario: Interactive start uses the packaged image

- **WHEN** an unprivileged user starts the installed Autolith on a terminal with fresh user state
- **THEN** the launcher runs the packaged active core
- **AND** it does not report that the fast startup image is missing or stale

#### Scenario: Format without a recorded root

- **WHEN** a retained version's image format records no source root
- **THEN** its active image record has the same fields as before this requirement
- **AND** its probe still passes against the installed share

### Requirement: Packaged repository clone check follows the installing owner

Acceptance SHALL expect the packaged `.git` to be owned by the owner of the installed prefix root: root for a native install, the prefix owner in Gentoo Prefix. A non-root clone of the packaged commit SHALL succeed in both.

#### Scenario: Native ownership

- **WHEN** the clone check runs against a native install
- **THEN** it expects the packaged `.git` to be owned by uid 0, and the clone obtains the packaged commit

#### Scenario: Prefix ownership

- **WHEN** the clone check runs against an install in a prefix whose root `/home/prefix/gentoo` is owned by the prefix owner
- **THEN** it expects the packaged `.git` to be owned by that owner, not uid 0
- **AND** the clone obtains the packaged commit

## MODIFIED Requirements

### Requirement: Installed share omits packaging and compile-only trees

`src_install` SHALL select runtime files from `${S}` and omit packaging and compile-only files. The share SHALL contain upstream `docs/` exactly as the release ships it. `script/bootstrap` SHALL be a tracked Gentoo stub. `USE=test` SHALL NOT install tests, and `src_test` SHALL remain an offline load/version check.

#### Scenario: Runtime docs and build-only files

- **WHEN** Portage stages the package
- **THEN** share includes the release's whole `docs/` tree, including prompt templates, agent reference files, release notes and screenshots
- **AND** it omits `flake.lock`, `nix/`, `bin/autolith-release`, `script/install`, `script/qlot-install.lisp`, `script/build-fff`, `script/build-fff.lisp`, `sbcl-source.sha256`, `native/fff/`, `AGENTS.md`, and `AUTOLITH.org`

#### Scenario: New upstream doc is installed

- **WHEN** a release adds a file under `docs/` that the runtime reads, such as `docs/annealing-prompt.org`
- **THEN** share includes that file without an ebuild change

#### Scenario: Packaging trees are absent after emerge

- **WHEN** the package is emerged
- **THEN** `/usr/share/autolith/tests` does not exist
- **AND** `/usr/share/autolith/server` does not exist
- **AND** `/usr/share/autolith/flake.nix` does not exist
- **AND** `/usr/share/autolith/.github` does not exist

#### Scenario: Gentoo bootstrap guidance

- **WHEN** the packaged `script/bootstrap` is invoked
- **THEN** it exits nonzero and directs the operator to re-emerge `dev-util/autolith` without contacting the network

### Requirement: Staged runtime input validation

The package SHALL reject the staged image when any of these hold:
- a built active-core manifest input is missing from the share tree
- a file that the packaged Autolith system definition declares is absent
- the staged active core fails its own probe against the staged tree
- a core manifest is unreadable or does not match packaged provenance

A newer manifest format version alone SHALL NOT be grounds for rejection.

#### Scenario: Staged manifest input is missing

- **WHEN** `src_install` stages an image without a path recorded in the active manifest
- **THEN** installation fails with a diagnostic naming the missing path

#### Scenario: Runtime data is missing outside the manifest

- **WHEN** the staged image omits the packaged release's onboarding resource
- **THEN** installation fails even if all active manifest paths are present

#### Scenario: Declared static file is missing

- **WHEN** the staged share lacks a static file that the packaged `autolith.asd` declares, such as `docs/annealing-prompt.org`
- **THEN** installation fails with a diagnostic naming that path

#### Scenario: Active core does not match the staged tree

- **WHEN** the staged active core's own probe rejects the staged tree, for example because its record names the Portage build directory as its source root
- **THEN** installation fails

#### Scenario: Newer manifest format

- **WHEN** a release writes its active image manifest in a newer format version
- **AND** the staged active core passes its own probe and the provenance checks
- **THEN** validation does not fail because of that version

#### Scenario: Recovery provenance differs

- **WHEN** the staged recovery manifest records a commit different from the packaged repository's HEAD
- **THEN** installation fails with a provenance diagnostic

#### Scenario: Every retained version

- **WHEN** retained versions build images in different manifest formats
- **THEN** the shared validator accepts each correct staged image
