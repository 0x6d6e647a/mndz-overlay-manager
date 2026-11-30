# Spec Delta

## ADDED Requirements

### Requirement: Storytold craft apps take git crates from the crates tarball

A Storytold craft app ebuild whose `src_prepare` calls `mndz-cargo_git_sources` SHALL build its git dependencies from the crates tarball's vendored directories. That call SHALL add `cargo_home/git/sources.toml` to Cargo's configuration with `@ECARGO_HOME@` replaced by the build's Cargo home. It SHALL leave `Cargo.toml` and `Cargo.lock` unchanged.

#### Scenario: Multi-revision craft app builds

- **WHEN** `app-office/deckcraft` 0.19.1 is emerged from an ebuild that calls `mndz-cargo_git_sources`, and its lock records `craft-codepage` and `craft-zip` at two craft-libs revisions each
- **THEN** the build compiles each of those crates once per revision and installs `deckcraft` and `deckcraft-cli`
- **AND** `deckcraft --version` and `deckcraft-cli --version` print `0.19.1`

#### Scenario: Upstream files stay unchanged

- **WHEN** `src_prepare` has run `mndz-cargo_git_sources`
- **THEN** `Cargo.toml` and `Cargo.lock` under `${S}` are byte-identical to the tag archive

### Requirement: Git-sources hook dies on a missing source

`mndz-cargo_git_sources` SHALL die before `src_compile` when the unpacked crates tarball has no `cargo_home/git/sources.toml`, or when a directory that file names does not exist.

#### Scenario: Old-format tarball

- **WHEN** an ebuild that calls `mndz-cargo_git_sources` unpacks a crates tarball with no `cargo_home/git/sources.toml`
- **THEN** `src_prepare` dies naming the missing file
- **AND** the build does not continue into `src_compile`

#### Scenario: Missing revision directory

- **WHEN** `sources.toml` names `@ECARGO_HOME@/git/craft-libs-92d392cf` and that directory is absent
- **THEN** `src_prepare` dies naming that directory

### Requirement: Patch-pin rules apply only to the old hook

The requirements on rewriting `[patch.*]` git pins, rejecting an unresolvable patch pin, registering a fetched direct git package, and rejecting a lock git package with no checkout SHALL apply only to an ebuild whose `src_prepare` calls `mndz-cargo_rewrite_patch_git_pins`. An ebuild that calls `mndz-cargo_git_sources` SHALL NOT rewrite or register any manifest entry.

#### Scenario: Committed ebuild on the old hook

- **WHEN** a committed cadcraft 0.20.1 ebuild that declares `GIT_CRATES` and calls `mndz-cargo_rewrite_patch_git_pins` is emerged
- **THEN** its `[patch.*]` git pins are rewritten onto the unpacked checkouts as before

#### Scenario: Ebuild on the git-sources hook

- **WHEN** an ebuild that calls `mndz-cargo_git_sources` is emerged
- **THEN** no `[patch.*]` line in `Cargo.toml` is rewritten
- **AND** no git package is registered in Cargo's config other than through `cargo_home/git/sources.toml`

## MODIFIED Requirements

### Requirement: EffectCraft keeps Linux git crates

EffectCraft's Linux git dependencies SHALL be vendored in its crates tarball as specified by `cargo-git-vendor`. A git crate named only from a windows-only or wasm-only target table SHALL also be vendored.

#### Scenario: Filmcraft pins survive on Linux

- **WHEN** the EffectCraft crates tarball is inspected after full-path materialize
- **THEN** it contains the Linux `filmcraft-*` git crates from that tag's lock under `cargo_home/git/`

#### Scenario: Crates also named by wasm or Windows stay

- **WHEN** the EffectCraft crates tarball is inspected after full-path materialize of a tag whose Linux set depends on `egui`, `eframe`, and `craft-update`, and a `wasm32` or Windows target table also names those packages
- **THEN** the tarball contains `egui`, `eframe`, and `craft-update` under `cargo_home/git/`

#### Scenario: A target-table-only git crate stays

- **WHEN** the EffectCraft crates tarball is inspected after full-path materialize of a tag whose lock git package is named only from a `wasm32` or windows target table
- **THEN** the tarball contains that package under `cargo_home/git/`

### Requirement: Storytold craft apps keep direct git dependencies

A Storytold craft app `src_prepare` SHALL leave workspace git dependencies that sit outside `[patch.*]` unchanged, whether it calls `mndz-cargo_rewrite_patch_git_pins` or `mndz-cargo_git_sources`.

#### Scenario: Craft-libs pins stay git dependencies

- **WHEN** `src_prepare` runs `mndz-cargo_rewrite_patch_git_pins` on a manifest whose `[workspace.dependencies]` pins `craft-print` and `craft-ui` by git rev and whose `[patch.crates-io]` pins `hayro` and `winit` by git rev
- **THEN** the `craft-print` and `craft-ui` lines stay git dependencies
- **AND** the `hayro` and `winit` lines become path dependencies

#### Scenario: Direct craft-pdf pin stays a git dependency

- **WHEN** `src_prepare` runs `mndz-cargo_rewrite_patch_git_pins` on a manifest whose workspace dependencies pin `craft-pdf` by git rev and whose `[patch.crates-io]` pins `krilla` at the same rev
- **THEN** the `craft-pdf` line stays a git dependency
- **AND** the `krilla` line becomes a path dependency

#### Scenario: Git-sources hook edits no manifest line

- **WHEN** `src_prepare` runs `mndz-cargo_git_sources` on a manifest that pins `craft-ui` by git rev and patches `winit` by git rev
- **THEN** both lines stay git dependencies

