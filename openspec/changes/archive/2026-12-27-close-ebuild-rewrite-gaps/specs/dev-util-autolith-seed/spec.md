# Spec Delta

## ADDED Requirements

### Requirement: Messages name no fixed SBCL version

A message that the ebuild prints or installs SHALL name `dev-lisp/sbcl` without a version, or with a version that is computed while the package is built or run. It SHALL NOT contain an SBCL version that is written into the ebuild. An atom in a message SHALL be a valid Portage atom.

#### Scenario: Host SBCL is too old

- **WHEN** the package is configured with an SBCL older than the floor of the packaged tag
- **THEN** the build stops with a message that names the host version and `>=dev-lisp/sbcl-<floor>[source]`, with the floor read from the packaged tag

#### Scenario: SBCL is missing at run time

- **WHEN** the installed `bin/autolith-runtime` finds no SBCL
- **THEN** it exits nonzero and says to set `AUTOLITH_SBCL` or to install `dev-lisp/sbcl`, without a version

#### Scenario: Dependency is raised

- **WHEN** `update` writes a version with a higher SBCL floor from an existing ebuild
- **THEN** no message of the new ebuild names the old floor

#### Scenario: Every retained version

- **WHEN** more than one autolith version stays in the overlay
- **THEN** each retained version satisfies this requirement

### Requirement: Advice for a different SBCL version

When the SBCL that the installed `bin/autolith-runtime` uses differs from the version that the package was built with, the adapter SHALL exit nonzero and name both versions. It SHALL say to re-emerge `dev-util/autolith`, or to unset `AUTOLITH_SBCL` when that variable names another SBCL. It SHALL NOT say to install SBCL.

#### Scenario: SBCL was upgraded after the build

- **WHEN** the package was built with SBCL 2.6.10 and the adapter finds SBCL 2.6.11
- **THEN** the message names both versions and says to re-emerge `dev-util/autolith`
- **AND** it does not say to install `dev-lisp/sbcl`

### Requirement: Optional recovery inputs follow the packaged release

A recovery input that only some releases record SHALL be required, in the staged recovery manifest and in the share tree, exactly when the packaged release's own recovery builder lists it. A file that the builder does not list SHALL NOT be a reason to reject the image, even when the share tree contains it.

#### Scenario: Release records the minimum version file

- **WHEN** the recovery builder lists `sbcl-minimum.version` and the staged recovery manifest has no entry for it
- **THEN** installation fails with a diagnostic that names the missing entry

#### Scenario: Release ships the file without recording it

- **WHEN** the share tree contains `sbcl-minimum.version`, the recovery builder does not list it, and the staged recovery manifest has no entry for it
- **THEN** validation does not fail because of that file

## MODIFIED Requirements

### Requirement: Private application layout and wrapper

The package SHALL install Autolith as a private application, with architecture-independent files under `/usr/share/autolith` and architecture-specific files under `/usr/$(get_libdir)/autolith`. The package SHALL NOT inherit `common-lisp-3` as the primary layout.

#### Scenario: Runtime payload and provenance

- **WHEN** Portage builds and installs the package
- **THEN** share contains `src/`, `autolith.asd`, `qlfile`, `qlfile.lock`, `sbcl.version`, `VERSION`, and the runtime `.qlot/` tree with the Quicklisp client, dist software, and ColorLisp `languages/` queries
- **AND** share contains `bin/autolith`, `bin/autolith-active`, `bin/autolith-runtime`, `bin/autolith-search-worker`, recovery sources and image builders hashed into the cores, and synthetic `sbcl-source`
- **AND** share contains `sbcl-source-releases.sha256` when the packaged tag has that file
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
