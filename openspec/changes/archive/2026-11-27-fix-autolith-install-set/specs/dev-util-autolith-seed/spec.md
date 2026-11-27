# Autolith seed spec delta

## ADDED Requirements

### Requirement: Staged runtime input validation

The package SHALL reject the staged image if a built active-core manifest input is missing from the share tree, a required runtime data file is absent, or a core manifest is unreadable, unsupported, or inconsistent with packaged provenance.

#### Scenario: Staged manifest input is missing

- **WHEN** `src_install` stages an image without a path recorded in the active manifest
- **THEN** installation fails with a diagnostic naming the missing path

#### Scenario: Runtime data is missing outside the manifest

- **WHEN** the staged image omits the packaged release's onboarding resource
- **THEN** installation fails even if all active manifest paths are present

#### Scenario: Recovery provenance differs

- **WHEN** the staged recovery manifest records a commit different from the packaged repository's HEAD
- **THEN** installation fails with a provenance diagnostic

## MODIFIED Requirements

### Requirement: Private application layout and wrapper

The package SHALL install Autolith as a private application, with architecture-independent files under `/usr/share/autolith` and architecture-specific files under `/usr/$(get_libdir)/autolith`. The package SHALL NOT inherit `common-lisp-3` as the primary layout.

#### Scenario: Runtime payload and provenance

- **WHEN** Portage builds and installs the package
- **THEN** share contains `src/`, `autolith.asd`, `qlfile`, `qlfile.lock`, `sbcl.version`, `VERSION`, and the runtime `.qlot/` tree with the Quicklisp client, dist software, and ColorLisp `languages/` queries
- **AND** share contains `bin/autolith`, `bin/autolith-active`, `bin/autolith-runtime`, `bin/autolith-search-worker`, recovery sources and image builders hashed into the cores, `sbcl-source-releases.sha256`, and synthetic `sbcl-source`
- **AND** libdir contains ELF shared objects, the `libexec` helper, and both cores and manifests
- **AND** Portage fabricates Git provenance from the selected install payload before building either core, then packs the repository with `git gc --prune=now`, a stat-less index via `read-tree HEAD`, and no sample hooks

#### Scenario: Wrapper entrypoint

- **WHEN** the package is emerged
- **THEN** `/usr/bin/autolith` exists and runs the packaged Autolith for `autolith --version`
- **AND** the wrapper sets SBCL, SBCL source root under share, native library and core paths under libdir, and wrapper-scoped Git `safe.directory` entries for share and its `.git`

#### Scenario: Two dests after emerge

- **WHEN** the package is emerged
- **THEN** `/usr/share/autolith/bin/autolith` exists
- **AND** `/usr/$(get_libdir)/autolith/lib/libfff_c.so` exists
- **AND** `/usr/share/common-lisp/systems/autolith.asd` is not installed by this package

#### Scenario: Fabricated git matches installed tracked files

- **WHEN** the package is emerged
- **THEN** `/usr/share/autolith/.git` exists
- **AND** `git -C /usr/share/autolith status --porcelain` (with `safe.directory` equal to that tree) is empty with `--untracked-files=all`
- **AND** packaged `HEAD` matches the selected tracked installed payload
- **AND** a non-root user in the wrapper environment can clone the packaged commit using `git clone --no-checkout --no-hardlinks /usr/share/autolith/ <destination>`

### Requirement: Installed share omits packaging and compile-only trees

`src_install` SHALL select runtime files from `${S}` and omit packaging, compile-only files, and human-only docs. Runtime onboarding data and prompt templates SHALL be installed when present. `script/bootstrap` SHALL be a tracked Gentoo stub. `USE=test` SHALL NOT install tests, and `src_test` SHALL remain an offline load/version check.

#### Scenario: Runtime docs and build-only files

- **WHEN** Portage stages the package
- **THEN** share includes `docs/onboarding-sources.org`, `docs/system-prompt.org`, and `docs/request-context.org` when present
- **AND** it omits human-only release notes, guides, and architecture docs, as well as `flake.lock`, `nix/`, `bin/autolith-release`, `script/install`, `script/qlot-install.lisp`, `script/build-fff`, `script/build-fff.lisp`, `sbcl-source.sha256`, `native/fff/`, `AGENTS.md`, and `AUTOLITH.org`

#### Scenario: Packaging trees are absent after emerge

- **WHEN** the package is emerged
- **THEN** `/usr/share/autolith/tests` does not exist
- **AND** `/usr/share/autolith/server` does not exist
- **AND** `/usr/share/autolith/flake.nix` does not exist
- **AND** `/usr/share/autolith/.github` does not exist

#### Scenario: Gentoo bootstrap guidance

- **WHEN** the packaged `script/bootstrap` is invoked
- **THEN** it exits nonzero and directs the operator to re-emerge `dev-util/autolith` without contacting the network

### Requirement: test USE gate

The ebuild SHALL include `test` in `IUSE` and set `RESTRICT` to include `!test? ( test )`. `src_test` SHALL run a minimal offline verification against the source tree when Portage allows the test phase. Staged install validation SHALL run regardless of the test USE flag. The ebuild SHALL NOT inherit `shell-completion` or declare bash/zsh/fish completion USE flags solely for Autolith (upstream provides no shell completion generator).

#### Scenario: tests restricted when USE=-test

- **WHEN** `USE=-test` and the package is emerged with `FEATURES=test`
- **THEN** the test phase is restricted and does not run package tests

#### Scenario: no shell-completion USE

- **WHEN** the ebuild is inspected
- **THEN** it does not declare `bash-completion`, `zsh-completion`, or `fish-completion` USE flags for Autolith shell integration

### Requirement: Operator smoke acceptance

The operator SHALL verify the published candidate under an unprivileged account, with successful candidate version output, healthy active and recovery probes, a clone of packaged provenance, and positive session-start evidence for the relocated helper and default tool registry. Acceptance SHALL include forced active failure followed by a successful pristine recovery.

#### Scenario: smoke commands

- **WHEN** the candidate is emerged
- **THEN** `autolith --version` exits successfully and reports the installed PV
- **AND** both packaged core probes report valid records
- **AND** an offline exercise builds the default tool registry and resolves the packaged search worker under the share directory

#### Scenario: Pristine recovery after active failure

- **WHEN** an unprivileged user forces the installed active path to fail with fresh user state
- **THEN** recovery clones the packaged commit and boots pristine committed source
- **AND** a version request reports the installed PV and exits successfully
