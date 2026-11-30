# Spec Delta

## MODIFIED Requirements

### Requirement: Manager-owned SRC_URI for cargo

After pycargoebuild inplace update on full path (or on content repair), the program SHALL rewrite the ebuild `SRC_URI` to the provenance-appropriate primary source line plus the assets-repository crates tarball URL for `{pn}-${PV}-crates.tar.xz` (`https://github.com/{owner}/{repo}/releases/download/` using `{owner}/{repo}` from `assets-path` `origin`), and SHALL NOT rely on `${CARGO_CRATE_URIS}` as the **registry** dependency distfile source for steady-state tarball-shaped ebuilds. Provenance `CargoGitTag` and `CargoGitTagGenerateLock`: the primary source line is the upstream GitHub source archive for the tag. Provenance `CargoCratesIo`: the primary source line is the canonical crates.io download distfile for the policy crate name and PV, `https://crates.io/api/v1/crates/<crate>/<pv>/download -> <p>.crate`.

The program SHALL treat `${CARGO_CRATE_URIS}` as list-era registry URIs **only when `CRATES` is non-empty**. When `CRATES` is empty, the rewrite SHALL preserve `GIT_CRATES` URI expansion (`${CARGO_CRATE_URIS}` as used for git crates) and SHALL preserve extra `SRC_URI` lines that are neither the GitHub/crates.io primary source nor the crates tarball (including rusty_v8 snapshot and Chromium GCS clang/rust-toolchain distfiles). The program SHALL NOT collapse those ebuilds to a two-line github-archive-plus-crates form. A Storytold craft app is the exception: its rewrite SHALL remove `GIT_CRATES` and the `${CARGO_CRATE_URIS}` line as specified by `cargo-git-vendor`, and its `SRC_URI` SHALL be the GitHub tag archive plus the crates tarball.

#### Scenario: Assets crates URL present

- **WHEN** the manager rewrites SRC_URI for `dev-util/hk` at PV `1.50.0`
- **THEN** SRC_URI references `hk-1.50.0-crates.tar.xz` under the origin assets-repo release for `hk-1.50.0`
- **AND** the primary source line is the upstream GitHub source archive

#### Scenario: CratesIo source distfile form

- **WHEN** the manager rewrites SRC_URI for `dev-util/biodiff` at any PV
- **THEN** the primary source line is `https://crates.io/api/v1/crates/biodiff/${PV}/download -> biodiff-${PV}.crate`
- **AND** the secondary line references `biodiff-${PV}-crates.tar.xz` under the origin assets-repo release for `biodiff-${PV}`

#### Scenario: Empty CRATES keeps GIT_CRATES and V8 extras

- **WHEN** the manager rewrites SRC_URI for `dev-util/codex` whose ebuild has empty `CRATES`, a `GIT_CRATES` map, `${CARGO_CRATE_URIS}`, a rusty_v8 snapshot line, and Chromium GCS clang/rust-toolchain lines
- **THEN** `GIT_CRATES` URIs and the extra V8/clang/rust-toolchain lines remain
- **AND** SRC_URI is not reduced to only the GitHub archive plus `{pn}-${PV}-crates.tar.xz`

#### Scenario: Crates URL uses origin owner and repo

- **WHEN** `assets-path` `origin` is `https://github.com/alice/overlay-assets.git` and the program writes a crates assets `SRC_URI`
- **THEN** the URL host path is `github.com/alice/overlay-assets/releases/download/`

#### Scenario: Lockless Git tag keeps the GitHub archive

- **WHEN** the manager rewrites SRC_URI for `dev-util/cargo-llvm-cov` at PV `0.9.1`
- **THEN** the primary source line is the upstream GitHub tag archive
- **AND** the assets line references `cargo-llvm-cov-0.9.1-crates.tar.xz`
- **AND** a `GIT_CRATES` fetch line using `${CARGO_CRATE_URIS}` remains when `CRATES` is empty and `GIT_CRATES` is declared

#### Scenario: Storytold craft app drops the git fetch line

- **WHEN** the manager rewrites SRC_URI for `media-gfx/cadcraft` whose donor has empty `CRATES`, a `GIT_CRATES` map, and `SRC_URI+=" ${CARGO_CRATE_URIS}"`
- **THEN** SRC_URI is the GitHub tag archive plus `cadcraft-${PV}-crates.tar.xz`
- **AND** the ebuild contains no `CARGO_CRATE_URIS`

### Requirement: Manager-owned crates tarball pack

For full-path Cargo materialize after successful pycargoebuild with `--use-crate-tarball`, the program SHALL create `{pn}-{pv}-crates.tar.xz` by: (1) parsing the provenance-appropriate `Cargo.lock` — provenance `CargoGitTag` and `CargoGitTagGenerateLock`: the clone’s lock at the policy lock root; provenance `CargoCratesIo`: the unpacked published crate’s `Cargo.lock` — for registry packages that declare a checksum; (2) for each such package, extracting the corresponding `{name}-{version}.crate` from the temporary distdir into a stage tree under `cargo_home/gentoo/{name}-{version}/` and writing `.cargo-checksum.json` with `package` set to the lockfile checksum and `files` an empty object; (3) creating the archive with system `tar` such that member paths are prefixed with `cargo_home/gentoo/…`, packing with the hermetic tar/xz rules specified by `hermetic-asset-materialize` (`XZ_OPT` from its pack xz threads requirement, numeric owner `0/0`); (4) writing the final file atomically (temp then rename) such that the path presented to `tar` for compression **always selects xz** (the program SHALL NOT use a temporary basename whose suffix causes `tar -a` / auto-compress to skip compression—for example a bare `.tmp` suffix on an otherwise `.tar.xz` product name—unless xz is forced by an explicit xz filter flag equivalent to `-J` / `--xz`); (5) after a successful archive write and rename to the final `{pn}-{pv}-crates.tar.xz` path, verifying that the final file is an xz-compressed stream (hard-fail with an error distinct from pycargoebuild failure if the body is plain tar or otherwise not xz). Pack SHALL hard-fail if a lock-listed registry crate file is missing from the distdir or if archive creation fails, with an error distinct from pycargoebuild failure. Git/path packages that are not registry crates with checksums SHALL NOT be required in the tarball (GIT_CRATES remain pycargoebuild’s ebuild concern), except for a Storytold craft app: its tarball SHALL also contain the vendored git directories and `cargo_home/git/sources.toml` specified by `cargo-git-vendor`, packed under the same tar/xz rules.

#### Scenario: Checksum JSON from lock

- **WHEN** the lock lists registry package `serde` version `1.0.200` with checksum `abc123` and the matching `.crate` is in the distdir
- **THEN** the packed tarball contains `cargo_home/gentoo/serde-1.0.200/.cargo-checksum.json` whose `package` field is `abc123`

#### Scenario: CratesIo pack includes published workspace members

- **WHEN** pack runs for a `CargoCratesIo` unit of `biodiff` at PV `1.2.1`
- **THEN** the packed tarball includes `cargo_home/gentoo/hexagex-0.2.3/` and `cargo_home/gentoo/biodiff-wfa2-sys-2.3.5/`
- **AND** the `-sys` crate directory contains the bundled WFA2-lib C sources

#### Scenario: Compression uses multi-threaded extreme xz

- **WHEN** the manager packs a crates tarball
- **THEN** the pack process uses system `tar` with `XZ_OPT` containing `-T` equal to the resolved `--xz-threads` value and `-9e` (hermetic-asset-materialize)

#### Scenario: Atomic temp still compresses as xz

- **WHEN** pack writes via a temporary path before renaming to `{pn}-{pv}-crates.tar.xz`
- **THEN** the produced final file is xz-compressed data (not a plain POSIX tar archive)

#### Scenario: Plain tar final path hard-fails

- **WHEN** archive creation leaves a final `*.tar.xz` path whose content is not an xz stream
- **THEN** pack hard-fails before assets publish treats the file as a successful crates distfile

#### Scenario: Missing crate after pycargo hard-fails pack

- **WHEN** `Cargo.lock` lists a registry package whose `.crate` is absent from the temporary distdir after pycargoebuild
- **THEN** pack fails with an error that is not reported solely as a pycargoebuild failure

#### Scenario: Atomic final path

- **WHEN** pack succeeds
- **THEN** the final `{pn}-{pv}-crates.tar.xz` path exists as a complete file (no partial final basename left from a failed mid-write)

#### Scenario: Storytold craft tarball carries git sources

- **WHEN** pack runs for `media-gfx/cadcraft` 0.20.1, whose lock records git packages
- **THEN** the tarball contains `cargo_home/gentoo/…` registry crates, `cargo_home/git/<repo>-<commit8>/…` vendored git packages, and `cargo_home/git/sources.toml`

#### Scenario: Non-craft tarball has no git sources

- **WHEN** pack runs for `dev-util/codex`
- **THEN** the tarball contains no `cargo_home/git/` member

### Requirement: Validate literal GitTag checkout conflicts

A `CargoGitTag` update SHALL inspect literal `GIT_CRATES` entries before shell evaluation can collapse duplicate keys. It SHALL hard-fail when one key maps to distinct checkout values. Full-path validation SHALL run after package-specific filtering and before crate packing. Reuse validation SHALL run before ebuild write and Manifest regeneration. Storytold craft apps SHALL be exempt, because their rewrite writes no `GIT_CRATES`.

#### Scenario: The generator emits a conflicting literal

- **WHEN** the selected lock passes preflight but generated ebuild text has a surviving conflicting key
- **THEN** the unit fails before packing, Manifest, smoke, or publication

#### Scenario: A reused ebuild contains a conflict

- **WHEN** asset reuse would carry forward conflicting literal checkout entries
- **THEN** the unit fails before ebuild write, Manifest, or smoke

#### Scenario: Identical rows do not create checkout ambiguity

- **WHEN** a literal has only distinct keys or identical repeated entries
- **THEN** the unit passes literal validation

#### Scenario: Craft app donor with duplicate winprint rows

- **WHEN** pdfcraft's donor ebuild declares `winprint` twice at different revisions and the rewrite targets a newer PV
- **THEN** literal validation does not reject the unit
- **AND** the written ebuild has no `GIT_CRATES`

### Requirement: Report GitTag checkout conflicts per package

A conflict rejection SHALL name the package and target PV, affected crates and revisions, and the one-checkout-per-name limitation of `GIT_CRATES`. Rejected units SHALL produce no held entry and SHALL follow normal per-package hard-failure handling.

#### Scenario: A selected conflict recurs

- **WHEN** a release with conflicting checkouts is selected for work again
- **THEN** update reports the rejection again
- **AND** unrelated packages can continue under normal scheduling

## ADDED Requirements

### Requirement: Preflight lock checkout conflicts outside the craft apps

For each planned `CargoGitTag` PV that needs update work, the manager SHALL inspect the selected revision's committed lock before container admission. It SHALL hard-fail the unit when a crate name has distinct locked git commits that survive package-specific handling. Storytold craft apps SHALL be exempt, because they vendor each revision separately as specified by `cargo-git-vendor`.

#### Scenario: Multi-revision craft releases proceed

- **WHEN** an update selects pdfcraft 0.22.0, deckcraft 0.19.1, and effectcraft 0.25.1 for work
- **THEN** no package is rejected for distinct locked git commits of one crate name
- **AND** each proceeds to the full or reuse path

#### Scenario: A non-craft lock conflict still fails

- **WHEN** an update selects a `CargoGitTag` package outside the Storytold craft apps whose lock records one crate name at two git commits that survive package-specific handling
- **THEN** that package hard-fails before clone or container admission

#### Scenario: A published asset is available

- **WHEN** an in-scope PV needs work and can reuse a published crates asset
- **THEN** the selected lock is still checked before the reuse path runs

#### Scenario: Codex filtering can affect the result

- **WHEN** a potential conflict in the Codex lock could be removed by its existing target-specific filter
- **THEN** the manager decides that conflict from the post-filter literal

#### Scenario: The lock is unavailable

- **WHEN** the selected lock cannot be fetched or parsed
- **THEN** the unit fails before container admission with a lock error identifying the source ref and path

## REMOVED Requirements

### Requirement: Preflight GitTag lock checkout conflicts

**Reason**: Storytold craft apps are now exempt, so the scenario that craft releases fail before containers no longer holds.
**Migration**: See "Preflight lock checkout conflicts outside the craft apps", which keeps the check for every other `CargoGitTag` package.


### Requirement: Storytold patch-pin rewrite hook

**Reason**: New Storytold craft ebuilds take git crates from the crates tarball. Their `src_prepare` calls `mndz-cargo_git_sources` instead of `mndz-cargo_rewrite_patch_git_pins`.
**Migration**: See `cargo-git-vendor` "Storytold git-sources hook". Committed ebuilds that still call the old function keep working until their next full-path bump rewrites them.

### Requirement: Storytold patch-pin hook keeps an existing prepare

**Reason**: Replaced by the same rule for the git-sources hook.
**Migration**: See `cargo-git-vendor` "Git-sources hook keeps an existing prepare".

### Requirement: Preserve verified pdfcraft Windows-only git pins

**Reason**: The exception existed only because `GIT_CRATES` holds one checkout per name. pdfcraft is a Storytold craft app, so both conflict checks exempt it, and its `winprint` revisions are vendored separately.
**Migration**: None. pdfcraft units are no longer checked for checkout conflicts.
