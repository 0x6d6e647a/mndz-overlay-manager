# sbcl-deps-assets Specification

## Purpose

SBCL/Autolith-style `DepsAndAssets` materialize (`.qlot/` + vendored fff), distfile naming, `sbcl.version` floor probe, preflight tools, and ebuild SBCL floor atom ownership.

## Requirements

### Requirement: Sbcl ecosystem under DepsAndAssets

The library SHALL support an update technique `DepsAndAssets` with ecosystem `Sbcl` for packages whose language dependency asset is an Autolith-style offline deps tarball and whose runtime floor is declared in upstream `sbcl.version`. Apply logic SHALL dispatch materialization, requirement probes, SBCL dependency atom rendering, and runtime-lane ceiling sources according to this ecosystem.

#### Scenario: Autolith policy uses Sbcl

- **WHEN** policy for `dev-util/autolith` uses `DepsAndAssets` with ecosystem `Sbcl` and GitHub source `luciusmagn/autolith` with tag prefix `v`
- **THEN** planning and apply use the SBCL floor probe, gentoo `dev-lisp/sbcl` ceilings, and deps tarball materialize/reuse path

### Requirement: sbcl.version floor probe

For each candidate package version under `DepsAndAssets Sbcl`, the library SHALL read the raw file `sbcl.version` at the corresponding upstream tag (repository root). The trimmed content SHALL be parsed as a dotted numeric version floor. An unparseable or missing file SHALL make that candidate unreadable as specified by `runtime-lanes`: it is skipped when it is not in the overlay, and it fails the plan when it is. Any other fetch failure SHALL fail the plan as specified by `runtime-lanes`.

#### Scenario: Floor from tag

- **WHEN** tag `v0.18.0` has `sbcl.version` containing `2.6.4`
- **THEN** the requirement floor for that candidate is `2.6.4`

#### Scenario: A failed fetch fails the plan

- **WHEN** fetching `sbcl.version` for the newest `dev-util/autolith` tag fails with HTTP 503
- **THEN** the plan fails with that error and no older version is selected in its place

#### Scenario: A newer tag has no floor

- **WHEN** the newest `dev-util/autolith` tag is not in the overlay and has no `sbcl.version` (HTTP 404)
- **THEN** that version is skipped and an older version may be selected

### Requirement: Distfile and release naming

For package name PN and version PV (without revision), the program SHALL name SBCL/Autolith dependency distfiles `{pn}-{pv}-deps.tar.xz`. Release tags SHALL be `{pn}-{pv}`. Names SHALL use the overlay package name (PN).

#### Scenario: autolith deps name

- **WHEN** publishing assets for package `autolith` at PV `0.18.0`
- **THEN** the distfile basename is `autolith-0.18.0-deps.tar.xz` and the release tag is `autolith-0.18.0`

### Requirement: Deps tarball layout contract

Full-path materialize for `DepsAndAssets Sbcl` SHALL produce a tarball whose contents include a top-level `.qlot/` directory suitable for offline Autolith bootstrap and a top-level `fff/` tree at the commit declared by upstream `native/fff/commit` for that tag. The `fff/` tree SHALL include the Cargo workspace members and `vendor/` output sufficient for `cargo build --offline --locked -p fff-c` of the fff C library package used by Autolith. The packed `fff/` tree SHALL NOT include neovim plugin, lua, tests, GitHub workflow, flake, or node `packages/` trees that that cargo build does not require.

#### Scenario: Offline fff inputs present

- **WHEN** a full-path materialize completes for a PV
- **THEN** the packed tarball contains `.qlot/` and `fff/` with vendored crates for offline cargo

#### Scenario: Packed fff omits unused plugin trees

- **WHEN** a full-path materialize completes for a PV
- **THEN** the packed `fff/` tree does not contain `plugin/`, `lua/`, `tests/`, `.github/`, or `packages/`

### Requirement: Materialize and reuse

Full-path materialize SHALL clone the GitHub tag, build the deps layout (network allowed only during materialize on the manager host), pack `{pn}-{pv}-deps.tar.xz`, and publish via the assets-publish path. When a release already provides that asset with matching trusted checksum (reuse), apply SHALL reuse without rematerializing.

#### Scenario: Reuse skips rematerialize

- **WHEN** `autolith-0.18.0-deps.tar.xz` exists on the assets release with matching hash
- **THEN** apply does not rebuild the qlot/fff tree for that unit solely to obtain the asset

### Requirement: SBCL atom on ebuild rewrite

When rewriting a `DepsAndAssets Sbcl` ebuild for a planned PV, the program SHALL ensure the ebuild declares a dependency atom that requires Gentoo `dev-lisp/sbcl` at least as new as the floor from `sbcl.version` for that PV, with subslot rebuild operator and `source` USE as required by the seed template contract (e.g. `>=dev-lisp/sbcl-<floor>:=[source]`). The program SHALL parameterize the deps assets `SRC_URI` with `${PV}`.

#### Scenario: Floor atom for 0.18.0

- **WHEN** apply writes autolith at PV `0.18.0` with floor `2.6.4`
- **THEN** the ebuild depends on SBCL ≥ 2.6.4 with `:=` and `[source]` consistent with the template
- **AND** the deps assets URL uses `${PV}`

### Requirement: Preflight tools for materialize

When a selected `DepsAndAssets Sbcl` package requires full-path materialize, preflight SHALL require `docker` and a usable materialize image as specified by `hermetic-asset-materialize`. The image SHALL provide the tools needed to produce the deps tarball (including `git`, `sbcl`, cargo for vendoring, and **`qlot` on `PATH`** from overlay `dev-lisp/qlot`, not a Quicklisp tree under `/home/builder/quicklisp` and not the operator `~/quicklisp/setup.lisp`). Reuse-only paths SHALL NOT require `docker` or those materialize-only tools solely because the package is Sbcl. The program SHALL NOT require Quicklisp at the operator home.

#### Scenario: Reuse without cargo

- **WHEN** apply will only reuse an existing deps asset for autolith
- **THEN** preflight does not fail solely due to missing `docker` or host `cargo` for that package

#### Scenario: Full path does not require operator Quicklisp

- **WHEN** full-path Autolith materialize runs and `~/quicklisp/setup.lisp` is absent on the host
- **THEN** preflight does not fail solely for that missing host file

### Requirement: Sbcl materialize uses product temp workspace

Full-path materialize for `DepsAndAssets Sbcl` SHALL perform clone, qlot/fff build stages, and packing under the unit `work/` and `out/` directories of the product temporary workspace defined by `temp-workspace`. Unit temporary trees SHALL follow the `temp-workspace` lifecycle (delete on success or soft-skip; retain on hard-fail with path in the error).

#### Scenario: Full-path sbcl work is under the run root

- **WHEN** full-path materialize runs for a `DepsAndAssets Sbcl` package PV
- **THEN** heavy temporary clone and stage directories for that unit are nested under the product run root unit tree rather than only as free-floating directories in the effective temp root

### Requirement: Sbcl deps tarball xz compression and verification

When full-path materialize for `DepsAndAssets Sbcl` packs `{pn}-{pv}-deps.tar.xz`, the program SHALL pack with the hermetic tar/xz rules specified by `hermetic-asset-materialize` (`XZ_OPT` from its pack xz threads requirement, numeric owner `0/0`), SHALL ensure packed `.qlot/qlot.conf` and `.qlot/source-registry.conf` contain no `/home/` pathnames, SHALL omit `:qlot-source-directory`, `:setup-file`, and a source-registry `:directory` entry that names a builder qlot checkout, and SHALL verify that the final deps path is an xz-compressed stream. If the final file is plain tar or otherwise not xz, pack SHALL hard-fail before assets publish treats the file as successful. The program SHALL NOT rewrite those builder paths to `/home/builder` or any other home directory.

#### Scenario: Sbcl deps pack uses extreme multi-thread xz

- **WHEN** the manager packs an Sbcl/Autolith deps tarball
- **THEN** the pack process uses `XZ_OPT` containing `-T` equal to the resolved `--xz-threads` value and `-9e` (hermetic-asset-materialize)

#### Scenario: Sbcl deps pack rejects non-xz body

- **WHEN** the final `{pn}-{pv}-deps.tar.xz` path is not an xz-compressed stream after pack
- **THEN** materialize hard-fails before assets publish treats the file as successful

#### Scenario: Packed qlot has no operator home

- **WHEN** the manager packs an Autolith deps tarball
- **THEN** `.qlot/qlot.conf` and `.qlot/source-registry.conf` do not contain `/home/`
- **AND** those files do not contain `:qlot-source-directory` or `:setup-file`
- **AND** `source-registry.conf` has no `:directory` entry
