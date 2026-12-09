# cargo-git-vendor Specification

## Purpose

Vendors the Cargo git dependencies of Storytold craft apps into their crates tarball as one directory source per locked git revision, so builds stay offline, keep the upstream manifest and lock unchanged, and support several revisions of one crate name.

## Requirements

### Requirement: Vendor every locked git package per revision

Full-path materialize of a Storytold craft app SHALL vendor every git package in its `Cargo.lock` into the crates tarball, including packages named only from windows-only or wasm-only target tables. Each locked git source (URL, reference kind, reference, and commit) SHALL get its own directory `cargo_home/git/<repo>-<commit8>/`, where `<repo>` is the last URL path segment without `.git` and `<commit8>` is the first eight hex digits of the locked commit.

#### Scenario: Two revisions of one crate name

- **WHEN** full-path materialize runs for `app-office/deckcraft` 0.19.1, whose lock records `craft-codepage` 0.1.0 at craft-libs commits `254e9a40…` and `d0193d7e…`
- **THEN** the crates tarball contains a `craft-codepage` package under `cargo_home/git/craft-libs-254e9a40/` and another under `cargo_home/git/craft-libs-d0193d7e/`

#### Scenario: Target-only git package is vendored

- **WHEN** a craft app's lock records a git package that only a windows-only target table names
- **THEN** the crates tarball contains that package under its revision's directory

#### Scenario: Craft app with no git packages

- **WHEN** a Storytold craft app's lock records no git package
- **THEN** the crates tarball has no `cargo_home/git/` directory

### Requirement: Vendored git packages are self-contained

Each vendored git package directory SHALL hold a manifest with no workspace-inherited fields. A path dependency on another package of the same git revision SHALL point to that package's directory inside the same revision directory. Each package directory SHALL contain a `.cargo-checksum.json` with `package` set to `null` and a `files` map of its file checksums.

#### Scenario: Workspace-inherited version and edition

- **WHEN** a locked craft-libs package declares `version.workspace = true` and `edition.workspace = true`
- **THEN** its vendored manifest states the version and edition explicitly
- **AND** an offline Cargo build reads that package without a workspace root

#### Scenario: In-repo path dependency

- **WHEN** a locked git package depends on a sibling package of the same repository by path
- **THEN** its vendored manifest points that dependency at the sibling's directory under the same `cargo_home/git/<repo>-<commit8>/` directory

### Requirement: Vendoring stays inside the locked graph

Vendoring a locked git package SHALL use the locked commit and SHALL NOT need any registry crate that the lock does not list, whatever optional features that package declares. The registry crates SHALL come from the unit's staged crates, not from a new download.

#### Scenario: Optional dependency the build disables

- **WHEN** a locked git package `krilla` declares an optional dependency `rustybuzz` that the app's build does not enable, and the lock does not list `rustybuzz`
- **THEN** vendoring `krilla` succeeds without `rustybuzz`

#### Scenario: Root patch redirects a registry dependency

- **WHEN** a locked git package depends on a registry crate name that the root manifest's `[patch.crates-io]` redirects to a git revision
- **THEN** vendoring resolves that dependency through the same patch, as the real build does

### Requirement: Vendor unused patch targets

Every git package listed under `[[patch.unused]]` in `Cargo.lock` SHALL be vendored into its revision's directory, like a locked package. When the staged crates lack its registry dependencies, the program SHALL resolve them online for vendoring only. Only the git packages SHALL be kept in the tarball. When that resolve fails, the unit SHALL hard-fail as a failed vendor run.

#### Scenario: Unused egui patch members

- **WHEN** designcraft 0.21.1's lock lists `egui_demo_lib`, `egui_inspection`, and `egui_system_font_provider` from the egui fork at `6d518fc7…` under `[[patch.unused]]`
- **THEN** the crates tarball contains those three packages under `cargo_home/git/egui-6d518fc7/`
- **AND** no registry crate that only they need is added to `cargo_home/gentoo/`

### Requirement: Git source fragment

A crates tarball with vendored git packages SHALL contain `cargo_home/git/sources.toml`. It SHALL hold one Cargo `[source]` replacement per locked git source: the original `git` URL with the same reference kind (`rev`, `branch`, or `tag`) and reference text as the lock, replaced by a `directory` source at `@ECARGO_HOME@/git/<repo>-<commit8>`, or at the package's parent directory below it when the package keeps its repository path.

#### Scenario: One replacement per revision

- **WHEN** cadcraft 0.20.1's lock records git sources at 5 distinct revisions
- **THEN** `cargo_home/git/sources.toml` declares 5 replaced git sources, each with its `rev` and a `directory` under `@ECARGO_HOME@/git/`

#### Scenario: Branch reference

- **WHEN** a lock source reads `git+https://example.org/x?branch=main#<commit>`
- **THEN** its replacement declares `branch = "main"`, not `rev`

#### Scenario: Package that keeps its repository path

- **WHEN** a lock records `harfbuzz-subset-sys` at harfbuzz commit `f32ed1e5…`
- **THEN** that source's replacement declares `directory = "@ECARGO_HOME@/git/harfbuzz-f32ed1e5/rust"`

### Requirement: Fail when one vendor run sees a name twice

When vendoring one git revision needs two packages with the same name and version from different sources, the unit SHALL hard-fail before Manifest, smoke, or publication. The message SHALL begin with `cargo git vendor failed:` and SHALL name the package, its version, and both sources.

#### Scenario: Duplicate inside one revision's closure

- **WHEN** a revision's packages and the root `[patch]` together need `craft-zip` 0.1.0 from two craft-libs commits
- **THEN** the unit fails with a message naming `craft-zip`, `0.1.0`, and both commits
- **AND** no Manifest, smoke container, or assets release is created for that unit

### Requirement: Report a failed vendor run

When vendoring a git revision fails for any other reason, the unit SHALL hard-fail with a message that begins with `cargo git vendor failed:`, names the git URL and reference, includes the first error line, and names `git-vendor.log` in the unit directory. That log SHALL hold the full output. A successful vendor step SHALL leave no such file.

#### Scenario: Revision cannot be fetched

- **WHEN** the git fetch for one locked revision fails
- **THEN** the unit fails with a message naming that URL and reference and `git-vendor.log`
- **AND** `git-vendor.log` in the unit directory holds the full output

### Requirement: Check the vendored set offline before smoke

After packing a crates tarball with vendored git packages, the program SHALL resolve the app's unchanged `Cargo.toml` and `Cargo.lock` offline and locked, against only the staged registry crates and the tarball's git sources, inside the materialize container. When that resolve fails, the unit SHALL hard-fail before Manifest, smoke, or publication with Cargo's error.

#### Scenario: Missing unused patch target is caught at pack

- **WHEN** a tarball for designcraft 0.21.1 lacks `egui_demo_lib` though the root manifest patches it
- **THEN** the unit fails in the materialize container with Cargo's message naming `egui_demo_lib`
- **AND** no smoke container starts for that unit

#### Scenario: Complete set passes

- **WHEN** the tarball holds every locked and unused-patch git package
- **THEN** the resolve succeeds and leaves `Cargo.lock` byte-identical

### Requirement: Craft ebuilds carry no GIT_CRATES

A Cargo rewrite of a Storytold craft app, on the full path and on reuse, SHALL write an ebuild with no `GIT_CRATES` declaration and no `SRC_URI+=" ${CARGO_CRATE_URIS}"` line. It SHALL keep the generated crate-license block, including the licenses of git packages.

#### Scenario: Donor with GIT_CRATES

- **WHEN** apply rewrites the cadcraft 0.20.1 donor, which declares `GIT_CRATES` and the fetch line, into a newer PV
- **THEN** the new ebuild declares no `GIT_CRATES` and has no `CARGO_CRATE_URIS` line
- **AND** its `SRC_URI` is the GitHub tag archive plus `cadcraft-${PV}-crates.tar.xz`

### Requirement: Storytold git-sources hook

A Cargo rewrite of a Storytold craft app SHALL make the ebuild inherit `mndz-cargo` after `cargo`, and its `src_prepare` SHALL call `mndz-cargo_git_sources` after `default`. The ebuild SHALL NOT call `mndz-cargo_rewrite_patch_git_pins`. A non-Storytold Cargo ebuild, including `dev-util/codex`, SHALL NOT gain that inherit or either call.

#### Scenario: Old hook is replaced

- **WHEN** a Cargo rewrite receives a Storytold craft ebuild whose `src_prepare` calls `default` and then `mndz-cargo_rewrite_patch_git_pins`
- **THEN** the result's `src_prepare` calls `default` and then `mndz-cargo_git_sources`
- **AND** the result does not call `mndz-cargo_rewrite_patch_git_pins`

#### Scenario: Missing phase gains the hook

- **WHEN** a Cargo rewrite receives a Storytold craft ebuild that inherits `cargo` before `desktop` and defines no `src_prepare`
- **THEN** the result inherits `mndz-cargo` after `cargo`
- **AND** the result defines `src_prepare` that calls `default` and then `mndz-cargo_git_sources`

#### Scenario: Codex stays on its own layout

- **WHEN** a Cargo rewrite writes `dev-util/codex`
- **THEN** the ebuild does not inherit `mndz-cargo`
- **AND** the ebuild calls neither `mndz-cargo_git_sources` nor `mndz-cargo_rewrite_patch_git_pins`

### Requirement: Craft apps without git packages get no hook

A Cargo rewrite of a Storytold craft app ebuild that declares no `GIT_CRATES` and calls neither `mndz-cargo_git_sources` nor `mndz-cargo_rewrite_patch_git_pins` SHALL leave it without the `mndz-cargo` inherit and the git-sources call. Its lock records no git package, so its crates tarball has no `cargo_home/git/sources.toml`.

#### Scenario: Craft app without git packages

- **WHEN** a Cargo rewrite receives a Storytold craft ebuild that declares no `GIT_CRATES` and calls neither function
- **THEN** the ebuild gains neither the `mndz-cargo` inherit nor a `mndz-cargo_git_sources` call

### Requirement: Git-sources hook keeps an existing prepare

When a Cargo rewrite inserts or replaces the git-sources hook in an existing `src_prepare`, every other statement in that phase SHALL remain. When that phase has no `default` call, the rewrite SHALL hard-fail the package before ebuild, Manifest, or commit mutation.

#### Scenario: Donor prepare body survives

- **WHEN** a Storytold craft ebuild's `src_prepare` calls `default` and then edits a source file
- **THEN** the result still edits that source file
- **AND** `mndz-cargo_git_sources` is called after `default` and before that edit

#### Scenario: Missing default hard-fails

- **WHEN** a Storytold craft ebuild's `src_prepare` does not call `default`
- **THEN** the package hard-fails before ebuild, Manifest, or commit mutation
- **AND** the ebuild file is left unchanged

### Requirement: Reuse requires the vendored layout

Reuse of a Storytold craft app's crates release SHALL require that the verified `{pn}-{pv}-crates.tar.xz` contains `cargo_home/git/sources.toml` whenever that PV's lock records a git package. A release without it SHALL make the package hard-fail before mutation, with guidance that the release predates vendored git sources and must be removed before the full path can republish it.

#### Scenario: Release packed before vendoring

- **WHEN** an assets release `pdfcraft-0.22.0` exists, its crates tarball verifies, and it has no `cargo_home/git/sources.toml`
- **THEN** pdfcraft hard-fails before ebuild, Manifest, or commit mutation
- **AND** the message names that release and says it predates vendored git sources

#### Scenario: Vendored release is reused

- **WHEN** an assets release for a craft app PV has a verified crates tarball that contains `cargo_home/git/sources.toml`
- **THEN** reuse proceeds without pycargoebuild, crate packing, or git vendoring

### Requirement: Vendored git packages keep their source identity

A vendored git package SHALL build under its original git source, so its Cargo `-C metadata` SHALL NOT depend on the Portage build directory or the package version and revision of the app being built.

#### Scenario: Version bump keeps git crate metadata

- **WHEN** cadcraft 0.20.1 and cadcraft 0.20.0 are built from vendored tarballs and both lock the egui fork at `6d518fc7…` with the same features and dependencies
- **THEN** each egui-fork package compiles with the same `-C metadata` in both builds

### Requirement: Vendor repository files a git package builds from

A vendored `harfbuzz-subset-sys` package SHALL keep its path within its repository, and the crates tarball SHALL also contain that repository's `src/` directory and `COPYING` file from the locked commit, at their repository paths under `cargo_home/git/<repo>-<commit8>/`. Upstream's package files SHALL stay unchanged.

#### Scenario: HarfBuzz subsetter sources are present

- **WHEN** full-path materialize runs for a wordcraft version whose lock records `harfbuzz-subset-sys` at harfbuzz commit `f32ed1e5…`
- **THEN** the crates tarball contains `cargo_home/git/harfbuzz-f32ed1e5/rust/harfbuzz-subset-sys/Cargo.toml`
- **AND** it contains `cargo_home/git/harfbuzz-f32ed1e5/src/harfbuzz-subset.cc` and `cargo_home/git/harfbuzz-f32ed1e5/COPYING`

#### Scenario: Offline build compiles the subsetter

- **WHEN** that wordcraft version is built from its crates tarball with no network
- **THEN** `harfbuzz-subset-sys` compiles `../../src/harfbuzz-subset.cc` from the tarball

#### Scenario: Other sources keep the flat layout

- **WHEN** the same lock also records craft-libs packages
- **THEN** each craft-libs package is directly under its `cargo_home/git/craft-libs-<commit8>/` directory

### Requirement: Fail when the repository layout changes

When the locked commit lacks the expected `harfbuzz-subset-sys` package path, `src/` directory or `COPYING` file, the unit SHALL hard-fail before Manifest, smoke, or publication. The message SHALL begin with `cargo git vendor failed:` and SHALL name the git source and the missing path.

#### Scenario: Upstream moves the package

- **WHEN** a lock records `harfbuzz-subset-sys` at a commit that has no `rust/harfbuzz-subset-sys/`
- **THEN** the unit fails with a message naming the harfbuzz source and `rust/harfbuzz-subset-sys`
- **AND** no smoke container starts for that unit

### Requirement: Reject a build script path the tarball lacks

When the build script of a vendored git package contains a string literal that begins with `../`, and that path does not exist relative to the package's vendored directory, the unit SHALL hard-fail before Manifest, smoke, or publication. The message SHALL begin with `cargo git vendor failed:` and SHALL name the package, its git source and the path. Comments SHALL NOT be checked.

#### Scenario: Unlisted package reads outside itself

- **WHEN** a vendored git package other than `harfbuzz-subset-sys` has a build script containing `.file("../../include/api.c")`, and the tarball has no such file
- **THEN** the unit fails with a message naming that package, its git source and `../../include/api.c`
- **AND** no smoke container starts for that unit

#### Scenario: Listed package passes

- **WHEN** `harfbuzz-subset-sys` is vendored with its repository's `src/`
- **THEN** its `../../src/harfbuzz-subset.cc` literal does not fail the unit

#### Scenario: Comment is ignored

- **WHEN** a build script mentions `"../../src"` only in a comment
- **THEN** the unit does not fail for that path
