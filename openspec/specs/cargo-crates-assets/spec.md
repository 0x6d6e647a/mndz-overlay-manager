## Purpose

Cargo ecosystem under `DepsAndAssets`: pycargoebuild crate-tarball materialize, manager-owned crates tarball pack, distfile naming, MSRV probe (including `rust-toolchain.toml` dotted channel), SRC_URI/`RUST_MIN_VER` ownership, rusty_v8 submodule sidecar, policy for hk/mise/usage/biodiff/codex, `dev-util/cargo-update`, `dev-util/cargo-outdated`, and `dev-util/sccache`, provenance `CargoGitTagGenerateLock`, preflight tools, and reuse vs full path.

## Requirements

### Requirement: Cargo ecosystem under DepsAndAssets

The library SHALL support `DepsAndAssets` with ecosystem `Cargo`. Policy SHALL declare a Cargo provenance: `CargoGitTag`, `CargoGitTagGenerateLock`, or `CargoCratesIo`. Policy MAY supply an optional lock subdirectory (relative to the repository root; `Nothing` means root) where `Cargo.lock` is expected, and an optional package subdirectory for the binary package (`Nothing` means same as lock root). The package subdirectory, when set, is the policy package: tag-floor discovery SHALL start there, and full-path materialize SHALL run `pycargoebuild` with that directory as its argument (workspace members such as usage’s `cli/`). When unset, tag-floor discovery and `pycargoebuild` SHALL start at the lock root. Provenance `CargoGitTag` and `CargoCratesIo` SHALL require an existing `Cargo.lock` at the lock root. Provenance `CargoGitTagGenerateLock` SHALL use that lock when it exists and SHALL create it when it is absent, as specified by lockless Git tag materialize. Cargo resolves the lockfile by walking parents. Apply SHALL require a `GitHub` update source for provenance `CargoGitTag` and `CargoGitTagGenerateLock` and SHALL hard-fail if the source is not GitHub; provenance `CargoCratesIo` packages MAY use a `GitHub` update source for version detection and tag-floor probing while materialization uses the published crates.io crate. A virtual workspace root (`[workspace]` without `[package]`) with no package subdirectory SHALL fail planning with an error that names the missing package subdirectory.

#### Scenario: usage package subdir

- **WHEN** policy for `dev-util/usage` uses `DepsAndAssets Cargo` with package subdirectory `cli` and lock at repository root
- **THEN** tag-floor discovery starts at `cli/Cargo.toml` and includes that package’s local path closure
- **AND** `pycargoebuild` runs with the `cli` directory as its directory argument (not the workspace root)

#### Scenario: hk root cargo

- **WHEN** policy for `dev-util/hk` uses `DepsAndAssets Cargo` with no subdirectories
- **THEN** both lock and package metadata are taken from the repository root and `pycargoebuild` runs at the repository root

#### Scenario: Virtual workspace without package subdirectory fails

- **WHEN** a Cargo package’s tagged root has `[workspace]` and no `[package]`, and policy sets no package subdirectory
- **THEN** planning hard-fails without treating the candidate as absent-floor `0.0.0`

#### Scenario: biodiff crates.io provenance

- **WHEN** policy for `dev-util/biodiff` uses `DepsAndAssets Cargo` with provenance `CargoCratesIo` and source GitHub `8051enthusiast`/`biodiff` with tag prefix `v`
- **THEN** version detection and tag-floor probing use that GitHub source
- **AND** full-path materialize uses the published crates.io crate for the target PV, not the git tag

#### Scenario: cargo-llvm-cov generates a missing lock

- **WHEN** policy for `dev-util/cargo-llvm-cov` uses provenance `CargoGitTagGenerateLock` and the tag has no `Cargo.lock`
- **THEN** version detection uses GitHub `taiki-e`/`cargo-llvm-cov` with tag prefix `v`
- **AND** full-path materialize creates `Cargo.lock` before `pycargoebuild`

### Requirement: Lockless Git tag materialize

For provenance `CargoGitTagGenerateLock`, full-path materialize SHALL follow the `CargoGitTag` clone, `pycargoebuild`, and pack steps inside the materialize container. Before `pycargoebuild`, an absent `Cargo.lock` at the lock root SHALL be created there with `cargo generate-lockfile`. An existing `Cargo.lock` SHALL be left unchanged. A non-zero `cargo generate-lockfile` SHALL hard-fail the unit and name the lock root.

#### Scenario: Missing lock is generated

- **WHEN** full-path materialize runs for provenance `CargoGitTagGenerateLock` and the tag checkout has no `Cargo.lock` at the lock root
- **THEN** the materialize container runs `cargo generate-lockfile` in that lock root before `pycargoebuild`
- **AND** the pack uses the generated `Cargo.lock`

#### Scenario: Existing lock is kept

- **WHEN** full-path materialize runs for provenance `CargoGitTagGenerateLock` and `Cargo.lock` is already at the lock root
- **THEN** the program does not run `cargo generate-lockfile`
- **AND** `pycargoebuild` and the pack use that existing lock

#### Scenario: Generate failure hard-fails

- **WHEN** `cargo generate-lockfile` exits non-zero for a `CargoGitTagGenerateLock` unit
- **THEN** the unit hard-fails and the error names the lock root
- **AND** `pycargoebuild` does not run

### Requirement: Git tag provenance still requires a lock

Provenance `CargoGitTag` SHALL hard-fail full-path materialize when `Cargo.lock` is absent at the lock root. That provenance SHALL NOT run `cargo generate-lockfile`.

#### Scenario: Missing lock is not generated

- **WHEN** full-path materialize runs for provenance `CargoGitTag` and `Cargo.lock` is absent at the lock root
- **THEN** the unit hard-fails
- **AND** the program does not run `cargo generate-lockfile`

### Requirement: pycargoebuild crate-tarball materialize

For `DepsAndAssets Cargo` with provenance `CargoGitTag`, full-path materialization of PV, the program SHALL: (1) clone the package’s GitHub source into the unit `work/` directory under the product temporary workspace defined by `temp-workspace` and check out the tag formed by the source tag prefix plus that PV; (2) run `pycargoebuild` with `--use-crate-tarball` against the package subdirectory when policy sets one, otherwise against the lock root, inplace-updating the working ebuild, without invoking `pkgdev manifest` (`-M`), so pycargoebuild does not create the crates archive, passing a manager-chosen `--crate-tarball-path` whose basename is `{pn}-{pv}-crates.tar.xz` and `--crate-tarball-prefix` `cargo_home/gentoo`, using a temporary distdir under the unit work area for fetched crates, and passing neither `-c`, `--crate-tarball`, `--no-write-crate-tarball`, `-u`, `-w`, `--write-crate-tarball`, `-C`, nor `--fill-crates`; (3) after pycargoebuild succeeds, pack the fetched registry crates into that tarball path under the unit `out/` as specified by the manager-owned crates tarball pack requirement; (4) not reimplement pycargoebuild’s crate fetch or license logic in Haskell. The program MAY parse `Cargo.lock` for packing and for MSRV. The temporary clone, temp distdir, and pack stage tree SHALL follow the `temp-workspace` unit lifecycle (delete the unit tree on success or soft-skip; retain on hard-fail with path in the error). Full-path clone, `pycargoebuild`, fetch, and pack SHALL run in the materialize container. The program SHALL NOT require host `rustc`, `cargo`, `pycargoebuild`, or `xz` for packing.

#### Scenario: Full path invokes pycargoebuild

- **WHEN** full-path materialize runs for `mise` at PV `2026.7.5`
- **THEN** the process runs `pycargoebuild` with `--use-crate-tarball` and a tarball path whose basename is `mise-2026.7.5-crates.tar.xz`
- **AND** that argv does not include `-c`, `--crate-tarball`, `--no-write-crate-tarball`, `-u`, `-w`, `--write-crate-tarball`, `-C`, or `--fill-crates`
- **AND** pycargoebuild stderr does not warn that the mode argument will be required

#### Scenario: Full path pack produces the crates tarball

- **WHEN** full-path materialize runs for `mise` at PV `2026.7.5` and pycargoebuild succeeds
- **THEN** the manager writes `mise-2026.7.5-crates.tar.xz` at the planned path and does not rely on pycargoebuild to create that file

#### Scenario: No host rustc gate

- **WHEN** full-path cargo materialize runs without `rustc` on the host PATH
- **THEN** packing is not failed solely due to missing host `rustc`

### Requirement: Cargo distfile and release naming

For Cargo packages, the program SHALL name the dependency distfile `{pn}-{pv}-crates.tar.xz` using the overlay package name PN and version PV without revision. Release tags SHALL remain `{pn}-{pv}`. The program SHALL pass this basename to pycargoebuild via `--crate-tarball-path` (for tarball mode / empty CRATES metadata) and SHALL write that same basename when packing after pycargoebuild, rather than relying on Cargo.toml package name defaults when they could differ from PN.

#### Scenario: mise crates name

- **WHEN** publishing assets for package `mise` at PV `2026.7.5`
- **THEN** the distfile basename is `mise-2026.7.5-crates.tar.xz` and the release tag is `mise-2026.7.5`

### Requirement: MSRV probe and RUST_MIN_VER

For each Cargo candidate or apply PV, the program SHALL determine Cargo floor facts through one planned tag snapshot, one canonical on-disk ebuild rule, and distinct decision, full-build, and reuse-write formulas.

The **tag floor** `T(pv)` SHALL be the numeric maximum effective `rust-version` over the **active** local package set at the candidate tag:

1. The policy package is the configured package subdirectory, otherwise the configured lock subdirectory, otherwise the repository root.
2. Effective rust-version for a package is a direct `[package].rust-version` if present, else a resolved `rust-version.workspace = true` against that package’s workspace document. The workspace document is the relative path in `package.workspace` when present, otherwise the lock-root then repository-root `Cargo.toml` `[workspace.package]` table. Direct `[package].rust-version` in the same file SHALL win over `[workspace.package].rust-version`.
3. The active set is the policy package plus local path dependencies enabled by the default emerge compile: listed `features` on the dependency line unioned with the dependency’s `default` features, honoring `default-features = false`, following `dep:` optional path deps those features enable. A feature token `name/feature` SHALL enable feature `feature` on path dependency `name` and SHALL enable optional `name` when that token is active. A weak token `name?/feature` SHALL NOT enable optional `name` by itself; if `name` is already enabled, it SHALL request `feature` on that dependency. The walk SHALL include `[dependencies]`, `[build-dependencies]`, and `[target]` tables that are not windows-only or wasm-only. The walk SHALL exclude `[dev-dependencies]`. `foo = { workspace = true }` SHALL resolve path and features from `[workspace.dependencies]`.
4. Target tables that match Linux, including `cfg(unix)`, Linux triples, and `cfg(not(windows))`, SHALL be active. Target tables that can match only windows or wasm SHALL be ignored. Target tables that match only macOS or BSD SHALL be **watched**: they are walked for comparison and SHALL NOT contribute to `T(pv)` or source harvest. If the max watched rust-version is strictly greater than the active max (absent active floor is less than a present watched floor), planning SHALL hard-fail and name the watched path, its floor, and the active floor.
5. A path that normalizes outside the tagged repository tree SHALL hard-fail the plan and name the path. An in-tree path dependency whose `Cargo.toml` is missing SHALL make the candidate **incomplete**. Unreadable feature or `dep:` syntax SHALL make the candidate incomplete. A target table whose condition cannot be evaluated SHALL do so only as the requirement on undecidable target tables specifies. `name/feature` and weak `name?/feature` SHALL NOT be treated as unreadable. Weak `dep:name?` SHALL be unreadable. An unknown workspace document for a needed inheritance marker SHALL make the candidate incomplete. Malformed TOML, a malformed present rust-version, transport/auth/server failure, and other fetch errors SHALL fail the plan. Cycles SHALL be visited once. `[patch]` path entries inside the tree SHALL be followed; a patch path that escapes the tree SHALL hard-fail.
6. `workspace.members` globs and `default-members` SHALL NOT define `T(pv)`. A glob SHALL NOT be treated as an empty member list.

Complete discovery with no declared rust-version anywhere in the active set is explicit tag-floor **absence**, except that a dotted `rust-toolchain.toml` channel MAY supply `T(pv)` as specified by the rust-toolchain.toml dotted channel as tag floor requirement. Candidate selection MAY substitute `"0.0.0"` only for that complete absence. Incomplete coverage SHALL NOT be treated as absence or as `"0.0.0"`: the candidate is not a parseable runtime requirement. The selected normalized tag floor, or explicit complete absence, plus completeness, reasons, and resolved-path provenance SHALL be retained in the runtime-lane plan and reused by adequacy and apply without another tagged Cargo.toml fetch.

For any bare PV with multiple local ebuild revisions, the authoritative on-disk ebuild SHALL be the highest numeric Gentoo revision among non-live same-PV ebuilds (bare PV before `-r1`, `-r1` before `-r2`, and so on). Live ebuilds SHALL NOT be donors or templates. This authoritative ebuild SHALL supply assessed content and the same-PV donor floor. When no same-PV ebuild exists, the template fallback SHALL be the highest non-live local ebuild from the plan's initial inventory, regardless of whether its PV is below or above the target.

The **decision floor** SHALL be the maximum of the planned tag floor and the authoritative same-PV ebuild's valid `RUST_MIN_VER`. A present planned PV SHALL be MSRV-adequate only when it has a valid normalized `RUST_MIN_VER` greater than or equal to that decision floor. A written floor above the decision floor SHALL NOT by itself need a content fix. If neither tag nor authoritative same-PV ebuild supplies a usable floor, the PV SHALL need work and SHALL require full-path materialization; absence SHALL NOT mean adequate.

Cargo candidate runtime-lane selection SHALL use the planned tag floor only and SHALL NOT use donor, template, or post-fetch harvest floors. Candidate selection SHALL substitute `"0.0.0"` only when active-set discovery completes with no declaration. That selection-only fallback SHALL NOT be treated as a declared decision/write floor.

The **build floor** for full-path materialization SHALL use a hybrid harvest: the maximum effective rust-version found (a) by walking the active local package set under the provenance source tree — provenance `CargoGitTag`: the cloned tree as used for `T(pv)`; provenance `CargoCratesIo`: the unpacked published crate, whose manifest declares no in-tree path dependencies — and (b) in only the package-root Cargo.toml of each registry crate extracted under pack stage `cargo_home/gentoo/{name}-{version}/`. The source-tree harvest SHALL NOT raise the floor from workspace members, benches, xtask, fixtures, or other tree manifests that are not in the active set. Nested examples or fixtures inside an extracted registry crate SHALL NOT contribute solely because they are below that crate directory. A malformed harvested Cargo.toml or malformed present rust-version declaration SHALL hard-fail the unit. Harvest SHALL resolve `rust-version.workspace = true` the same way as tag discovery. Harvest SHALL NOT use the `RUST_MIN_VER` field left in pycargoebuild's inplace working ebuild. On a version bump, the build floor SHALL be `max(tag floor, source harvest, registry harvest)` and SHALL NOT use a previous-PV template floor. On a same-PV rewrite, it SHALL additionally include the authoritative same-PV donor floor.

After source harvest and registry harvest are known, if `max(source harvest, registry harvest)` is strictly greater than the rust ceiling of the lane that selected the PV, the unit SHALL hard-fail before ebuild, Manifest, asset-publication, or commit mutation. The error SHALL name the planned tag floor, the harvest floor, the lane ceiling, and the PV. The program SHALL NOT switch the planned reuse/full route to recover.

The **reuse-write floor** SHALL be the maximum of the planned tag floor and the valid `RUST_MIN_VER` of the canonical selected template. Reuse SHALL perform no clone, crate download, or harvest. Incomplete tag coverage SHALL NOT produce a reuse-write floor from `"0.0.0"`. If neither operand is usable, the unit requires full materialization: it SHALL take the full path when no release tag exists, but an existing release tag SHALL hard-fail the package because automatic release mutation is not supported. A reuse bump MAY preserve a conservative-high floor from another PV indefinitely; the program SHALL NOT be required to schedule a full path solely to lower it.

The program SHALL write the build floor on a full path or the reuse-write floor on a reuse path as exactly one direct `RUST_MIN_VER` assignment, removing duplicate direct assignments from the template. A full-path unit that obtains no tag floor, no source/registry harvest, and no authoritative same-PV donor SHALL hard-fail before ebuild, Manifest, asset-publication, or commit mutation. Versions SHALL be compared numerically and normalized to three numeric components for comparison and writing (for example `1.91` becomes `1.91.0`, and `1.100` is above `1.99`). The manager SHALL NOT invent a hand-rolled `>=dev-lang/rust-...` BDEPEND line; the rust/cargo eclass owns toolchain dependency expansion.

#### Scenario: Root rust-version present

- **WHEN** the policy package declares direct `rust-version = "1.88.0"`, no harvest or same-PV donor exceeds it, and the PV is written
- **THEN** the ebuild receives `RUST_MIN_VER="1.88.0"` and subsequent adequacy admits that value

#### Scenario: Missing root rust-version uses max deps and donor

- **WHEN** the active tag set has no declaration, full-path harvest is at most `1.90.0`, and the authoritative same-PV ebuild has `RUST_MIN_VER="1.95.0"`
- **THEN** a same-PV rewrite keeps `RUST_MIN_VER="1.95.0"` and subsequent adequacy admits it

#### Scenario: No MSRV signal hard-fails

- **WHEN** a full-path unit has no planned tag floor, no source or extracted-registry harvest, and no authoritative same-PV donor floor
- **THEN** that unit fails without writing an ebuild, Manifest, published asset, or eclass-default-only minimum

#### Scenario: Missing reuse signal with no release takes full path

- **WHEN** no release tag exists and neither the planned tag floor nor the canonical selected template has a usable floor
- **THEN** the unit takes the full path so harvest can determine a floor

#### Scenario: Missing reuse signal conflicts with existing release

- **WHEN** a release tag exists but neither the planned tag floor nor the canonical selected template has a usable floor
- **THEN** the package hard-fails before mutation with the conflicting release identity instead of attempting reuse or automatic release replacement

#### Scenario: Bump harvest raises the floor

- **WHEN** a full-path bump has planned tag floor `1.91` and an extracted registry package-root manifest declares `rust-version = "1.95"`
- **THEN** the written `RUST_MIN_VER` is `1.95.0` and subsequent decision floors admit it

#### Scenario: Nested registry fixture does not raise the floor

- **WHEN** an extracted registry package root declares `rust-version = "1.91"` but a nested example Cargo.toml declares `1.99`
- **THEN** that nested example alone does not raise the registry harvest above `1.91.0`

#### Scenario: Bump does not carry a stale donor floor

- **WHEN** a package full-path bumps to a new PV, tag and harvest floors are `1.91`, and the canonical fallback template from another PV has `RUST_MIN_VER="1.95.0"`
- **THEN** the written `RUST_MIN_VER` is `1.91.0` because the cross-PV template is not a full-path bump operand

#### Scenario: Same-PV rewrite never lowers the authoritative floor

- **WHEN** the highest same-PV revision has `RUST_MIN_VER="1.95.0"` and full-path tag and harvest floors are `1.91.0`
- **THEN** the rewrite keeps `RUST_MIN_VER="1.95.0"`

#### Scenario: Highest numeric revision is authoritative

- **WHEN** a package has same-PV bare, `-r2`, and `-r10` ebuilds in arbitrary discovery order
- **THEN** `-r10` supplies assessed content, donor floor, and same-PV template, and a live `9999` ebuild does not participate

#### Scenario: Written floor above the tag probe is adequate

- **WHEN** the authoritative present ebuild has `RUST_MIN_VER="1.95.0"` and the planned tag floor is `1.91.0`
- **THEN** content assessment does not report that PV solely because the written floor is not equal to `1.91.0`

#### Scenario: Candidate selection keeps donor out

- **WHEN** a candidate's tag floor is `1.91.0` and its authoritative same-PV donor is `1.95.0`
- **THEN** runtime-lane candidate selection uses `1.91.0`, while content adequacy uses decision floor `1.95.0`

#### Scenario: Direct tag absence is distinct from selection fallback

- **WHEN** every active-set manifest at the tag parses successfully but none has a declared rust-version
- **THEN** candidate selection may use `0.0.0`, but decision and write logic retain an absent tag floor rather than using `0.0.0` as an ebuild minimum

#### Scenario: Invalid tagged metadata fails closed

- **WHEN** a needed Cargo.toml is malformed or contains a malformed present rust-version value
- **THEN** planning fails instead of treating the value as absent or selecting a later fallback as if the manifest were valid

#### Scenario: Workspace inheritance marker remains deferred

- **WHEN** a probed package declares `rust-version.workspace = true` without a direct Rust-version declaration in that manifest
- **THEN** the marker is not treated as malformed or as a direct floor in that file
- **AND** the effective floor is taken from the workspace document when that document is known
- **AND** the candidate is incomplete when the workspace document cannot be identified

#### Scenario: Workspace inheritance marker resolves

- **WHEN** the policy package declares `rust-version.workspace = true` and the workspace document has `[workspace.package] rust-version = "1.91"`
- **THEN** the planned tag floor is `1.91.0`

#### Scenario: Reuse bump may remain conservative-high

- **WHEN** a reuse bump has planned tag floor `1.91.0` and its canonical cross-PV fallback template has `RUST_MIN_VER="1.95.0"`
- **THEN** reuse writes `1.95.0`, considers that value adequate, and is not required to schedule a later full path solely to lower it

#### Scenario: Path closure excludes unrelated workspace members

- **WHEN** `dev-util/usage` policy starts at `cli/`, `cli` path-depends on crates that declare `1.91`, and `benches/shadows/mise` or `xtask` declare `1.99` or omit rust-version
- **THEN** the planned tag floor and source harvest are `1.91.0` and are not raised by those unrelated members

#### Scenario: Default-enabled optional path dep is included

- **WHEN** the policy package enables a feature that turns on an optional local `dep:` path crate declaring `1.92`, and the policy package itself declares `1.91`
- **THEN** the planned tag floor is `1.92.0`

#### Scenario: Namespaced dep/feature tokens are readable

- **WHEN** the policy package default features include `vfox/vendored-lua` and `vfox` is a local path crate, or a path crate’s features table lists `usage-argv/spec`
- **THEN** that candidate is complete rather than incomplete for unreadable feature syntax
- **AND** `vfox/vendored-lua` requests feature `vendored-lua` on the `vfox` path crate

#### Scenario: Weak namespaced feature does not enable an optional path crate

- **WHEN** a path crate’s enabled features include only `usage-test?/completions` and `usage-test` is an optional local path crate declaring a higher rust-version
- **THEN** that optional crate alone does not raise the planned tag floor

#### Scenario: Dev-dependency path crate is excluded

- **WHEN** a local path crate appears only under `[dev-dependencies]` and declares a higher rust-version than the policy package
- **THEN** that crate alone does not raise the planned tag floor

#### Scenario: Incomplete coverage is not a zero floor

- **WHEN** an in-tree path dependency listed by the policy package has no Cargo.toml at the tag
- **THEN** that candidate is not selected for any rust lane and is not treated as requirement `0.0.0`

#### Scenario: Escaping path hard-fails

- **WHEN** a path dependency or `package.workspace` normalizes above the tagged repository root
- **THEN** planning hard-fails and the error names that path

#### Scenario: Watched macos-only crate that would raise T hard-fails

- **WHEN** the Linux-active set’s max rust-version is `1.91` and a macos-only target-table path crate declares `1.95`
- **THEN** planning hard-fails and the error names the watched path, `1.95.0`, and the active floor

#### Scenario: Watched macos-only crate at the same floor does not fail

- **WHEN** the Linux-active set’s max rust-version is `1.91` and a macos-only target-table path crate also declares `1.91`
- **THEN** planning succeeds with tag floor `1.91.0` and source harvest does not depend on that macos-only crate

#### Scenario: Windows-only target table is ignored

- **WHEN** a path crate is reachable only through a windows-only target table and declares `1.99`
- **THEN** that crate does not raise `T(pv)` and does not hard-fail as a watched raise

#### Scenario: Harvest above the selected lane ceiling hard-fails before write

- **WHEN** a full-path Cargo PV was selected under rust ceiling `1.92` with planned tag floor `1.91` and registry harvest is `1.95`
- **THEN** the unit fails before overlay ebuild, Manifest, asset publication, or commit
- **AND** the error names the tag floor, harvest floor, lane ceiling, and PV

#### Scenario: CratesIo source harvest walks the unpacked crate

- **WHEN** a `CargoCratesIo` full-path unit has an unpacked published crate whose active manifests declare no rust-version, and an extracted registry crate under pack stage `cargo_home/gentoo/` declares `rust-version = "1.80"`
- **THEN** the written `RUST_MIN_VER` is `1.80.0`

### Requirement: Cargo target_env classification

The Cargo tag-floor walk and the source-tree harvest SHALL evaluate `cfg` atoms named `target_env`. The value `gnu` SHALL hold for the Linux family only. The value `msvc` SHALL hold for the Windows family only. The value `musl` and every other value SHALL NOT hold for Linux, macOS, BSD, Windows, or wasm. A target table that matches no modeled family SHALL be ignored and SHALL NOT make the candidate incomplete because of that `target_env` atom.

#### Scenario: Musl-only path crate does not raise the floor

- **WHEN** the policy package declares `rust-version = "1.91"` and a path crate declaring `1.99` is reachable only through `cfg(all(target_os = "linux", target_env = "musl"))`
- **THEN** the candidate is complete
- **AND** the planned tag floor and source harvest are `1.91.0`

#### Scenario: Gnu path crate is active on Linux

- **WHEN** the policy package declares `rust-version = "1.91"` and a path crate declaring `1.92` is reachable only through `cfg(all(target_os = "linux", target_env = "gnu"))`
- **THEN** the planned tag floor is `1.92.0`

#### Scenario: Msvc-only path crate is ignored

- **WHEN** a path crate declaring `1.99` is reachable only through `cfg(all(target_os = "windows", target_env = "msvc"))`
- **THEN** that crate does not raise the planned tag floor and does not make the candidate incomplete

#### Scenario: Unknown target_env value does not make the candidate incomplete

- **WHEN** a path crate declaring `1.99` is reachable only through `cfg(target_env = "sgx")`
- **THEN** the candidate is complete and that crate does not raise the planned tag floor

### Requirement: Cargo CPU target_arch classification

The Cargo tag-floor walk and the source-tree harvest SHALL evaluate `cfg` atoms named `target_arch`. `wasm32` and `wasm64` SHALL hold for the wasm family only. The values `x86_64`, `x86`, `aarch64`, `arm`, `loongarch64`, `mips`, `mips64`, `powerpc`, `powerpc64`, `riscv32`, `riscv64`, `s390x`, `sparc`, and `sparc64` SHALL hold for every non-wasm family and SHALL NOT hold for wasm. The program SHALL treat a condition with any other `target_arch` value as one it cannot evaluate.

#### Scenario: Codex musl allocator table is ignored

- **WHEN** a path crate declaring `1.99` is reachable only through `cfg(all(target_os = "linux", target_env = "musl", any(target_arch = "x86_64", target_arch = "aarch64")))` and the rest of the active set declares `1.91`
- **THEN** the candidate is complete and the planned tag floor is `1.91.0`

#### Scenario: CPU-arch path crate is active

- **WHEN** the policy package declares `rust-version = "1.91"` and a path crate declaring `1.93` is reachable only through `cfg(target_arch = "x86_64")`
- **THEN** the planned tag floor is `1.93.0`

#### Scenario: Wasm-only path crate stays ignored

- **WHEN** a path crate declaring `1.99` is reachable only through `cfg(target_arch = "wasm32")`
- **THEN** that crate does not raise the planned tag floor and does not make the candidate incomplete

#### Scenario: Unlisted target_arch stays incomplete

- **WHEN** a path crate is reachable only through `cfg(target_arch = "nvptx64")`
- **THEN** the candidate is incomplete and is not selected as requirement `0.0.0`

### Requirement: Cargo win7 target_vendor classification

The Cargo tag-floor walk and the source-tree harvest SHALL evaluate `cfg` atoms named `target_vendor` whose value is `win7` or `apple`. Neither value SHALL hold for Linux, macOS, BSD, Windows, or wasm. A target table that matches no modeled family because of that atom SHALL be ignored and SHALL NOT make the candidate incomplete. The program SHALL treat a condition with any other `target_vendor` value, including `unknown`, as one it cannot evaluate.

#### Scenario: Windows table that excludes win7 is ignored

- **WHEN** the policy package declares `rust-version = "1.91"` and a path crate declaring `1.99` is reachable only through `cfg(all(windows, not(target_vendor = "win7")))`
- **THEN** the candidate is complete
- **AND** the planned tag floor is `1.91.0`

#### Scenario: A table for every non-win7 target stays active

- **WHEN** the policy package declares `rust-version = "1.91"` and a path crate declaring `1.94` is reachable only through `cfg(not(target_vendor = "win7"))`
- **THEN** the planned tag floor is `1.94.0`

#### Scenario: Apple-only table is ignored

- **WHEN** the policy package declares `rust-version = "1.86"` and a path crate declaring `1.99` is reachable only through `cfg(target_vendor = "apple")`
- **THEN** the candidate is complete
- **AND** the planned tag floor is `1.86.0`

#### Scenario: Unix table that excludes apple stays active

- **WHEN** the policy package declares `rust-version = "1.86"` and a path crate declaring `1.94` is reachable only through `cfg(all(unix, not(target_vendor = "apple")))`
- **THEN** the planned tag floor is `1.94.0`

#### Scenario: Other target_vendor values stay incomplete

- **WHEN** a path crate is reachable only through `cfg(target_vendor = "unknown")`
- **THEN** the candidate is incomplete and is not selected as requirement `0.0.0`

### Requirement: rust-toolchain.toml dotted channel as tag floor

When active-set discovery for a Cargo candidate completes with no `rust-version` declaration, the program SHALL read `rust-toolchain.toml` at the lock root (else the repository root). If that file’s `channel` is a dotted numeric version (optional leading `v`), `T(pv)` SHALL be that normalized three-component version and SHALL take precedence over substituting `"0.0.0"` for rust-version absence. Channel values that are not dotted versions (`stable`, `nightly`, date nightlies, or malformed) SHALL NOT supply a tag floor. Complete absence of both a rust-version and a dotted channel remains explicit tag-floor absence. A malformed `rust-toolchain.toml` that cannot be parsed SHALL fail the plan.

#### Scenario: Codex channel becomes T(pv)

- **WHEN** the active set at tag `rust-v0.153.3` declares no `rust-version` and `codex-rs/rust-toolchain.toml` has `channel = "1.95.0"`
- **THEN** planned tag floor `T(pv)` is `1.95.0`
- **AND** candidate selection does not use `0.0.0` for that PV

#### Scenario: stable channel does not invent a floor

- **WHEN** the active set has no `rust-version` and `rust-toolchain.toml` has `channel = "stable"`
- **THEN** that file does not supply `T(pv)`
- **AND** complete absence rules still apply

### Requirement: rusty_v8 submodule sidecar

When full-path Cargo materialize runs for `dev-util/codex` and that unit’s provenance lock pins a crates.io `v8` package, the program SHALL treat a rusty_v8+recursive-submodules snapshot as a required pin-keyed companion **separate from** the Codex crates release. Full-path SHALL: (1) parse the `v8` name/version/checksum from the provenance lock; (2) if mndz-overlay-assets already has basename `rusty-v8-${ver}-with-submodules.tar.xz` **and** GitHub release tag `rusty-v8-${ver}` provides that asset, and downloaded bytes verify against the assets-worktree checksum sidecars, reuse it without cloning; (3) otherwise clone `https://github.com/denoland/rusty_v8` at tag `v${ver}` with recursive submodules inside the materialize container, pack under the hermetic tar/xz rules, and publish a new assets release whose tag, GitHub release name, and asset basename are keyed by crate version (`rusty-v8-${ver}` / `rusty-v8-${ver}-with-submodules.tar.xz`), not by Codex PV. The program SHALL write overlay `RUSTY_V8_VER` and the rusty-v8 `SRC_URI` download tag from that pin. The program SHALL NOT pack this tree into `{pn}-{pv}-crates.tar.xz`. The program SHALL NOT attach the snapshot to GitHub release tag `codex-${PV}`. Chromium clang and rust-toolchain GCS objects SHALL remain ebuild `SRC_URI` distfiles, not overlay-assets.

A package other than `dev-util/codex` SHALL NOT harvest or require this sidecar, including other Cargo GitTag packages whose lock might pin crates.io `v8`. Harvest SHALL remain gated on overlay package `dev-util/codex`, not on the presence of a crates.io `v8` pin in an arbitrary Cargo lock. A second overlay package that needs a pin-keyed assets companion SHALL introduce a named companion record (identity, pin source, ebuild assignment, harvest, consumers) rather than a package-specific exception in package-PV SRC_URI parameterization.

Codex crates required-asset lookup for tag `codex-${PV}` SHALL be `{pn}-{pv}-crates.tar.xz` only. Absence of a rusty_v8 snapshot SHALL NOT make an existing crates release partial.

#### Scenario: Same v8 pin reuses the snapshot

- **WHEN** full-path materialize runs for `codex` 0.153.4 and the lock still pins `v8` `150.4.0` and assets already hold `rusty-v8-150.4.0-with-submodules.tar.xz` under tag `rusty-v8-150.4.0` with verifying checksums
- **THEN** apply does not clone `denoland/rusty_v8`
- **AND** it still publishes `{pn}-0.153.4-crates.tar.xz` as a new crates sidecar
- **AND** the written ebuild `RUSTY_V8_VER` is `150.4.0`
- **AND** rusty-v8 `SRC_URI` still downloads from tag `rusty-v8-150.4.0`

#### Scenario: Pin change harvests a new snapshot

- **WHEN** full-path materialize runs for `dev-util/codex` whose lock pins `v8` `150.5.0` and no rusty_v8 snapshot exists for `150.5.0`
- **THEN** the container clones tag `v150.5.0` with recursive submodules
- **AND** it publishes `rusty-v8-150.5.0-with-submodules.tar.xz` on GitHub release tag `rusty-v8-150.5.0` whose release name is `rusty-v8-150.5.0`
- **AND** the written ebuild `RUSTY_V8_VER` is `150.5.0`

#### Scenario: hk is unaffected

- **WHEN** full-path materialize runs for `dev-util/hk`
- **THEN** apply does not harvest or require a rusty_v8 snapshot

#### Scenario: Missing snapshot does not partial the crates tag

- **WHEN** release tag `codex-0.153.4` has `codex-0.153.4-crates.tar.xz` and no rusty-v8 asset
- **THEN** that crates tag is complete for Codex crates reuse/full-path classification
- **AND** rusty-v8 is looked up on tag `rusty-v8-${ver}` instead

### Requirement: Package-owned assets URI parameterization for Cargo

When rewriting or assessing Cargo ebuild assets `SRC_URI`, the program SHALL use the package-owned tag rule from `deps-assets`. Write SHALL rewrite only package-owned mndz-overlay-assets release tags and `{pn}-` filenames to `{pn}-${PV}`. Write SHALL NOT retag `rusty-v8-…` as `codex-${PV}` (or any other overlay `{pn}-${PV}`). Adequacy SHALL require `${PV}` only on package-owned assets URLs. A Codex ebuild whose crates URL uses `codex-${PV}` and whose rusty-v8 URL uses tag `rusty-v8-${RUSTY_V8_VER}` SHALL be adequate for asset URI parameterization.

#### Scenario: Codex crates and rusty-v8 URLs together are adequate

- **WHEN** a `dev-util/codex` ebuild has `…/download/codex-${PV}/codex-${PV}-crates.tar.xz` and `…/download/rusty-v8-${RUSTY_V8_VER}/rusty-v8-${RUSTY_V8_VER}-with-submodules.tar.xz`
- **THEN** asset URI parameterization does not need work
- **AND** write leaves the rusty-v8 release tag unrewritten to `codex-${PV}`

#### Scenario: Frozen crates URL still needs work

- **WHEN** a Cargo ebuild has `…/download/hk-0.50.0/hk-0.50.0-crates.tar.xz` and no `${PV}`
- **THEN** asset URI parameterization needs work

### Requirement: Overlay PN vs pin-identity collision

The program SHALL fail closed when an overlay package name prefix-collides with a reserved pin-keyed assets identity. The reserved identity for the rusty_v8 snapshot is `rusty-v8`. Collision is any of: overlay PN equals the identity; `{pn}-` is a prefix of `{identity}-`; `{identity}-` is a prefix of `{pn}-`. The hardcoded policy map SHALL NOT contain a colliding PN. Rewrite and adequacy SHALL hard-fail rather than treat a colliding tag as package-owned.

#### Scenario: Current overlay PNs do not collide with rusty-v8

- **WHEN** the hardcoded policy map is checked against identity `rusty-v8`
- **THEN** no overlay PN collides (`codex`, `hk`, `mise`, `usage`, `biodiff`, and the other mapped names)

#### Scenario: Hypothetical rusty package is rejected

- **WHEN** an overlay package PN `rusty` would be rewritten or assessed against a `rusty-v8-150.4.0` assets tag
- **THEN** the program hard-fails the collision instead of rewriting that tag to `rusty-${PV}`

### Requirement: Chromium GCS filenames from v8/DEPS for Codex

When `dev-util/codex` full-path (or overlay write after rusty_v8 harvest/reuse) has a crates.io `v8` pin that **differs** from the donor ebuild `RUSTY_V8_VER`, the program SHALL parse `v8/DEPS` from the rusty_v8 tree (fresh recursive clone, or `v8/DEPS` extracted from the verified snapshot tarball) without executing it as Python. From the GCS blocks `'third_party/llvm-build/Release+Asserts'` and `'third_party/rust-toolchain'` it SHALL take the unique `Linux_x64/` object whose `condition` is exactly `host_os == "linux"`, with basename prefixes `clang-llvmorg-` and `rust-toolchain-` respectively, and SHALL write those basenames as `CLANG_DIST` and `RUST_TC_DIST`. Zero or more than one keep-set match, missing `v8/DEPS`, or a non-GCS dep type SHALL hard-fail the unit. When the lock pin **equals** donor `RUSTY_V8_VER`, the program SHALL copy the donor `CLANG_DIST` and `RUST_TC_DIST` assignments and SHALL NOT clone rusty_v8 solely to re-parse DEPS. Those GCS objects SHALL remain Chromium `SRC_URI` distfiles (`https://commondatastorage.googleapis.com/chromium-browser-clang/Linux_x64/…`), not overlay-assets.

A 150.4.0 `v8/DEPS` SHALL yield `clang-llvmorg-23-init-10931-g20b6ec66-11.tar.xz` and `rust-toolchain-4c4205163abcbd08948b3efab796c543ba1ea687-4-llvmorg-23-init-10931-g20b6ec66.tar.xz`.

#### Scenario: 150.4.0 DEPS round-trips seed filenames

- **WHEN** the parser reads `v8/DEPS` from rusty_v8 tag `v150.4.0`
- **THEN** `CLANG_DIST` is `clang-llvmorg-23-init-10931-g20b6ec66-11.tar.xz`
- **AND** `RUST_TC_DIST` is `rust-toolchain-4c4205163abcbd08948b3efab796c543ba1ea687-4-llvmorg-23-init-10931-g20b6ec66.tar.xz`

#### Scenario: Same pin copies donor GCS lines

- **WHEN** full-path materialize runs for a new Codex PV whose lock still pins `v8` `150.4.0` and the donor ebuild already has that `RUSTY_V8_VER` and matching GCS filenames
- **THEN** apply does not clone rusty_v8 solely to parse DEPS
- **AND** the written ebuild keeps the donor `CLANG_DIST` and `RUST_TC_DIST`

#### Scenario: Pin change without parseable DEPS hard-fails

- **WHEN** Codex full-path harvests rusty_v8 for a new pin and `v8/DEPS` has no unique Linux_x64 `host_os == "linux"` `clang-llvmorg-` object
- **THEN** the unit hard-fails before overlay commit
- **AND** apply does not invent a clang tarball name

### Requirement: Windows-only git remotes omitted from GIT_CRATES

When writing or repairing `GIT_CRATES` for a Cargo GitTag ebuild other than `dev-util/codex`, the program SHALL keep a lock git package that any manifest edge names, including an edge that sits only under a windows-only or wasm-only target table. Dev-dependencies are not edges. For `dev-util/codex`, the program SHALL omit a lock git package when every such edge is windows-only or wasm-only. That omit includes `microsoft/mxc` and `appcontainer_common`.

#### Scenario: mxc dumped

- **WHEN** the manager writes `GIT_CRATES` for `dev-util/codex`
- **THEN** the map has no `microsoft/mxc` entry
- **AND** Linux git remotes such as `crossterm` remain

#### Scenario: A Linux edge keeps a crate also named on Windows or wasm

- **WHEN** a Cargo GitTag rewrite sees a lock git package named by a dependency that is outside windows-only and wasm-only target tables
- **AND** a Windows or `wasm32` target table also names that package
- **THEN** `GIT_CRATES` includes that package

#### Scenario: A wasm-only git package is omitted

- **WHEN** a Cargo GitTag rewrite for `dev-util/codex` sees a lock git package named only from a `wasm32` target table
- **THEN** `GIT_CRATES` omits that package

#### Scenario: A wasm-only git package stays

- **WHEN** a Cargo GitTag rewrite for a package other than `dev-util/codex` sees a lock git package named only from a `wasm32` target table
- **THEN** `GIT_CRATES` includes that package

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

### Requirement: Git crate fetch line

When a Cargo rewrite writes an ebuild with empty `CRATES` and a `GIT_CRATES` declaration, the ebuild SHALL contain `SRC_URI+=" ${CARGO_CRATE_URIS}"` after the assets crates tarball line. An ebuild with empty `CRATES` and no `GIT_CRATES` declaration SHALL NOT gain that line.

#### Scenario: Empty CRATES and GIT_CRATES gains the fetch line

- **WHEN** a Cargo rewrite receives an ebuild with empty `CRATES`, a `GIT_CRATES` map, a GitHub source archive line, and an assets crates tarball line, and the ebuild does not contain `CARGO_CRATE_URIS`
- **THEN** the result contains `SRC_URI+=" ${CARGO_CRATE_URIS}"` after the assets crates tarball line
- **AND** the assets crates tarball line remains

#### Scenario: Empty CRATES without GIT_CRATES omits the fetch line

- **WHEN** a Cargo rewrite receives an ebuild with empty `CRATES`, a GitHub source archive line, and an assets crates tarball line, and the ebuild does not declare `GIT_CRATES`
- **THEN** the result does not contain `CARGO_CRATE_URIS`
- **AND** the assets crates tarball line remains

### Requirement: Cargo reuse path skips pycargoebuild

When a planned Cargo PV needs work, has a derivable reuse-write floor, is not forced full, and an assets release provides every required asset basename including `{pn}-{pv}-crates.tar.xz`, the program SHALL reuse those assets when downloaded bytes pass expected Manifest/trusted-hash verification. For `dev-util/codex`, the crates tag’s required set SHALL NOT include the rusty_v8 snapshot; that snapshot SHALL be reused or harvested as specified by the rusty_v8 submodule sidecar requirement. Reuse SHALL NOT run pycargoebuild, manager crate packing, rusty_v8 clone, or crates-tag release publication. It MAY rewrite KEYWORDS, `RUST_MIN_VER`, `RUSTY_V8_VER`, GCS filename assignments, and SRC_URI for plan adequacy, SHALL ensure steady-state tarball shape has empty `CRATES`, then SHALL run `ebuild ... manifest` and verify as for other `DepsAndAssets` ecosystems.

If the crates release tag exists but any required **crates-tag** asset is missing, or if the PV is forced full because no reuse-write floor is derivable, the package SHALL hard-fail before mutation because full publication cannot update, replace, or delete an existing release tag. Absence of the crates release tag SHALL permit the full path. A missing rusty_v8 snapshot for a new `v8` pin SHALL NOT by itself force the crates full path when the crates tag is absent; full-path SHALL harvest the snapshot as specified by the rusty_v8 submodule sidecar requirement.

#### Scenario: Clean reuse no pycargoebuild

- **WHEN** all required release assets for `usage-3.5.4` exist, their bytes verify, and its reuse-write floor is derivable
- **THEN** apply does not invoke pycargoebuild for that unit

#### Scenario: Clean reuse no manager crate pack

- **WHEN** all required release assets for `usage-3.5.4` exist, their bytes verify, and its reuse-write floor is derivable
- **THEN** apply does not run manager crate packing for that unit

#### Scenario: Reuse clears list-era CRATES

- **WHEN** reuse applies for a PV whose canonical template still has a non-empty `CRATES` list
- **THEN** the written ebuild has empty `CRATES` suitable for crate-tarball packaging

#### Scenario: Existing release cannot satisfy forced-full Cargo unit

- **WHEN** all required assets exist but the Cargo PV is forced full because it has no derivable reuse-write floor
- **THEN** the package hard-fails with release-tag guidance and does not run pycargoebuild or mutate local/remote assets

#### Scenario: Existing tag missing asset hard-fails

- **WHEN** the crates release tag for a planned Cargo PV exists but `{pn}-{pv}-crates.tar.xz` is missing from that release
- **THEN** the package hard-fails before overlay mutation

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

### Requirement: Cargo preflight tools

When any classified **full-path** unit uses `DepsAndAssets Cargo`, preflight SHALL require `docker` and a usable materialize image as specified by `hermetic-asset-materialize`. The image SHALL provide `pycargoebuild` and at least one fetcher among `wget` and `aria2c`. Preflight SHALL NOT require host `pycargoebuild`, `wget`, `aria2c`, `xz`, or `rustc` solely because a cargo package needs work. Reuse-only cargo units SHALL NOT fail preflight solely because those host tools or `docker` are missing.

#### Scenario: Missing pycargoebuild

- **WHEN** `update` selects `dev-util/mise`, a cargo unit is classified full path, and `docker` is not available
- **THEN** preflight fails before apply (image provides `pycargoebuild`; host binary is not a substitute)

#### Scenario: Missing both wget and aria2c

- **WHEN** a cargo unit is classified full path and the materialize image is unusable
- **THEN** preflight fails before package mutation (fetchers live in the image, not on the host PATH)

#### Scenario: aria2 alone does not satisfy fetcher preflight

- **WHEN** a cargo unit is classified full path and only a host binary named `aria2` (without `c`) exists
- **THEN** that host binary does not satisfy full-path cargo preflight; `docker` and the image are required

#### Scenario: Reuse-only cargo skips host pycargoebuild

- **WHEN** a cargo package needs work and every cargo unit is classified reuse
- **THEN** preflight does not fail solely because host `pycargoebuild` or a fetcher is missing

### Requirement: Soft advisory when cargo full path will use wget

The host wget/aria2 speed advisory specified previously for host-PATH `pycargoebuild` SHALL NOT be emitted solely because `aria2c` is absent from the **host** `PATH`. The materialize image SHOULD provide `aria2c`; image-internal fetcher choice is not an operator host preflight.

#### Scenario: Full-path cargo with wget only warns once

- **WHEN** `update` will full-path materialize a cargo package and `aria2c` is not on the **host** `PATH`
- **THEN** the program does not emit `pycargoebuild is using wget; install aria2 for faster crate fetches` solely for that host PATH

#### Scenario: aria2c present no advisory

- **WHEN** `update` will full-path materialize a cargo package and `aria2c` is on the host `PATH`
- **THEN** the program does not emit the wget/aria2 speed advisory solely for that package set

#### Scenario: Reuse-only cargo no advisory

- **WHEN** a cargo package needs work but every cargo unit is classified reuse (no full-path cargo materialize)
- **THEN** the program does not emit the wget/aria2 speed advisory solely for missing host `aria2c`

### Requirement: Hardcoded cargo packages enabled

The hardcoded policy map SHALL set `DepsAndAssets` with ecosystem `Cargo` for `dev-util/hk`, `dev-util/mise`, and `dev-util/usage` with their existing GitHub sources (`jdx` / respective repos / tag prefix `v`) and provenance `CargoGitTag`, for `dev-util/biodiff` with GitHub source `8051enthusiast`/`biodiff` (tag prefix `v`) and provenance `CargoCratesIo`, and for `dev-util/codex` with GitHub source `openai`/`codex` (tag prefix `rust-v`), lock subdirectory `codex-rs`, package subdirectory `codex-rs/cli`, and provenance `CargoGitTag`. Those packages SHALL NOT remain `Unsupported` solely for cargo CRATES regeneration. Policy for `usage` SHALL use package subdirectory `cli` when required for package metadata. Policy for `codex` SHALL restrict runtime-lane arches to amd64 as specified by `runtime-lanes`. Policy for `media-gfx/photocraft` SHALL use GitHub source `storytold`/`photocraft` (tag prefix `v`), provenance `CargoGitTag`, no lock subdirectory, package subdirectory `apps/photocraft`, and SHALL restrict runtime-lane arches to `amd64`, `x86`, `arm`, `arm64`, `ppc64`, `loong`, `riscv`, `sparc`, and `s390`.
Policy for `app-office/deckcraft`, `app-office/designcraft`, `app-office/gridcraft`, `app-office/wordcraft`, `app-text/pdfcraft`, `media-gfx/cadcraft`, `media-gfx/figcraft`, `media-gfx/lightcraft`, `media-gfx/vectorcraft`, `media-sound/soundcraft`, `media-video/effectcraft`, and `media-video/filmcraft` SHALL each use GitHub source `storytold`/`<package-name>` (tag prefix `v`), provenance `CargoGitTag`, no lock subdirectory, package subdirectory `apps/<package-name>`, and SHALL restrict runtime-lane arches to `amd64`, `x86`, `arm`, `arm64`, `ppc64`, `loong`, `riscv`, `sparc`, and `s390`.

#### Scenario: mise technique

- **WHEN** policy is resolved for `dev-util/mise`
- **THEN** the technique is `DepsAndAssets Cargo` with provenance `CargoGitTag` and the source is GitHub `jdx/mise` with tag prefix `v`

#### Scenario: usage not Unsupported

- **WHEN** policy is resolved for `dev-util/usage`
- **THEN** the technique is not `Unsupported`

#### Scenario: biodiff technique

- **WHEN** policy is resolved for `dev-util/biodiff`
- **THEN** the technique is `DepsAndAssets Cargo` with provenance `CargoCratesIo` and the source is GitHub `8051enthusiast`/`biodiff` with tag prefix `v`

#### Scenario: codex technique

- **WHEN** policy is resolved for `dev-util/codex`
- **THEN** the technique is `DepsAndAssets Cargo` with provenance `CargoGitTag`, lock subdirectory `codex-rs`, package subdirectory `codex-rs/cli`, and the source is GitHub `openai/codex` with tag prefix `rust-v`

#### Scenario: photocraft technique

- **WHEN** policy is resolved for `media-gfx/photocraft`
- **THEN** the technique is `DepsAndAssets Cargo` with provenance `CargoGitTag`, no lock subdirectory, and package subdirectory `apps/photocraft`
- **AND** the source is GitHub `storytold/photocraft` with tag prefix `v`
- **AND** the runtime-lane allowlist is `amd64`, `x86`, `arm`, `arm64`, `ppc64`, `loong`, `riscv`, `sparc`, and `s390`

#### Scenario: Storytold craft app technique

- **WHEN** policy is resolved for `app-office/deckcraft`, `app-office/designcraft`, `app-office/gridcraft`, `app-office/wordcraft`, `app-text/pdfcraft`, `media-gfx/cadcraft`, `media-gfx/figcraft`, `media-gfx/lightcraft`, `media-gfx/vectorcraft`, `media-sound/soundcraft`, `media-video/effectcraft`, or `media-video/filmcraft`
- **THEN** the technique is `DepsAndAssets Cargo` with provenance `CargoGitTag`, no lock subdirectory, and package subdirectory `apps/<package-name>`
- **AND** the source is GitHub `storytold/<package-name>` with tag prefix `v`
- **AND** the runtime-lane allowlist is `amd64`, `x86`, `arm`, `arm64`, `ppc64`, `loong`, `riscv`, `sparc`, and `s390`

### Requirement: cargo-llvm-cov policy

The hardcoded policy map SHALL set `dev-util/cargo-llvm-cov` to `DepsAndAssets` Cargo with provenance `CargoGitTagGenerateLock`, GitHub source `taiki-e`/`cargo-llvm-cov`, tag prefix `v`, no lock subdirectory, and no package subdirectory. The runtime-lane arch allowlist SHALL be empty, admitting every discovered runtime arch.

#### Scenario: Policy lookup

- **WHEN** policy is resolved for `dev-util/cargo-llvm-cov`
- **THEN** the technique is `DepsAndAssets` Cargo with provenance `CargoGitTagGenerateLock`
- **AND** the source is GitHub `taiki-e`/`cargo-llvm-cov` with tag prefix `v`
- **AND** there is no lock subdirectory and no package subdirectory
- **AND** the runtime-lane arch allowlist is empty

### Requirement: Photocraft donor body survives Cargo rewrite

A Cargo full-path or reuse rewrite of `media-gfx/photocraft` SHALL preserve `IUSE`, `REQUIRED_USE`, conditional dependencies, `src_compile`, `src_install`, `src_test`, the desktop integration install, and every `LICENSE` term outside the generated crate-license block. The rewrite SHALL still update the PV filename, KEYWORDS, `RUST_MIN_VER`, `CRATES`, the generated crate-license block, and the assets `SRC_URI` as specified for Cargo.

#### Scenario: USE contract survives a newer PV

- **WHEN** apply rewrites the `0.1.1` donor into a newer numeric PV
- **THEN** the new ebuild still declares `IUSE="+gui +cli +portal +X +wayland test"` and the seed `REQUIRED_USE`
- **AND** `src_test` still runs workspace tests excluding `photocraft-web` and `xtask`
- **AND** `SCOWL` remains in `LICENSE`

#### Scenario: Generated crate block may change

- **WHEN** the newer tag's lock changes the generated crate-license block
- **THEN** that generated block is updated
- **AND** the `SCOWL`, `OFL-1.1`, `ISC`, and `CC0-1.0` terms outside that block remain

### Requirement: Storytold craft donor body survives Cargo rewrite

A Cargo rewrite of a Storytold craft app SHALL preserve `IUSE`, `REQUIRED_USE`, conditional dependencies, `src_compile`, `src_install`, `src_test`, desktop integration, a donor `CRAFT_FONTS_DIR` export, and every `LICENSE` term outside the generated crate-license block.

#### Scenario: USE contract survives a newer PV

- **WHEN** apply rewrites a craft-app donor into a newer numeric PV
- **THEN** the new ebuild still declares the donor `IUSE` and `REQUIRED_USE`, including any per-app flag
- **AND** `src_test` still runs workspace tests excluding `<name>-web` and `xtask`
- **AND** when the donor exported `CRAFT_FONTS_DIR=/usr/share/craft-fonts`, that export remains

#### Scenario: Generated crate block may change

- **WHEN** the newer tag's lock changes the generated crate-license block
- **THEN** that generated block, `CRATES`, `RUST_MIN_VER`, `KEYWORDS`, and the assets `SRC_URI` are updated
- **AND** `LICENSE` terms outside the generated block remain

### Requirement: cargo-llvm-cov donor body survives Cargo rewrite

A Cargo rewrite of `dev-util/cargo-llvm-cov` SHALL preserve `IUSE`, `RESTRICT`, `RDEPEND`, `BDEPEND`, the `/usr/bin/cargo-llvm-cov` wrapper install, the donor's `src_prepare` including its wrapper prefix step and any `test-helper` path rewrite, `src_test` including the `trybuild` and `ui_test` skips, and `QA_FLAGS_IGNORED`. The rewrite SHALL still update the PV filename, `KEYWORDS`, `RUST_MIN_VER`, `CRATES`, `GIT_CRATES`, the generated crate-license block, and the assets `SRC_URI`.

#### Scenario: Bump keeps the wrapper and the test phase

- **WHEN** apply rewrites the `0.9.0` donor into PV `0.9.1`
- **THEN** the new ebuild still installs the wrapper at `/usr/bin/cargo-llvm-cov` and the binary at `/usr/libexec/cargo-llvm-cov/cargo-llvm-cov`
- **AND** `src_test` still skips `trybuild` and `ui_test`
- **AND** `src_prepare` still rewrites the `test-helper` git pin to a local path
- **AND** `RDEPEND` still includes unslotted `llvm-core/llvm`

#### Scenario: Bump drops the git crate

- **WHEN** apply rewrites the `0.9.2-r1` donor into PV `0.9.4`, whose lock has no git packages
- **THEN** the new ebuild declares no `GIT_CRATES`
- **AND** `src_prepare` keeps the guarded `test-helper` rewrite and the wrapper prefix step unchanged
- **AND** the wrapper install and `src_test` are unchanged

### Requirement: CratesIo materialize from the published crate

For `DepsAndAssets Cargo` with provenance `CargoCratesIo`, full-path materialization of PV SHALL, inside the materialize container: (1) download the published crate for the policy crate name at that PV from the canonical crates.io download endpoint into the unit distdir using `aria2c` with its default User-Agent (the image-provided fetcher posture shared with pycargoebuild’s own crate fetches); (2) unpack the `.crate` into the unit `work/` source area such that the unpacked directory name matches `{p}`; (3) run `pycargoebuild` with `--use-crate-tarball` against the unpacked crate root with the same inplace, `-M`, `--crate-tarball-path` (`{pn}-{pv}-crates.tar.xz`), and `--crate-tarball-prefix` (`cargo_home/gentoo`) arguments as the GitTag lane, passing neither `-c`, `--crate-tarball`, `--no-write-crate-tarball`, `-u`, `-w`, `--write-crate-tarball`, `-C`, nor `--fill-crates`, using a temporary distdir under the unit work area; (4) pack the fetched registry crates from the unpacked crate’s `Cargo.lock` per the manager-owned crates tarball pack requirement. The program SHALL hard-fail the unit when the published crate for the PV cannot be fetched (naming the endpoint and PV), when the published crate’s package name differs from the overlay package name (naming both), or when the unpacked crate lacks `Cargo.lock`. The program SHALL NOT silently fall back to GitTag provenance or to the GitHub tag archive. The unit workspace and lifecycle SHALL follow `temp-workspace` exactly as for the GitTag lane. Full-path download, unpack, `pycargoebuild`, fetch, and pack SHALL run in the materialize container.

#### Scenario: Crate distfile fetch and unpack

- **WHEN** CratesIo materialize runs for `biodiff` at PV `1.2.1`
- **THEN** `aria2c` downloads `biodiff-1.2.1.crate` from the crates.io download endpoint with its default User-Agent
- **AND** the unpacked work source is the directory `biodiff-1.2.1/` containing `Cargo.toml` and `Cargo.lock`

#### Scenario: Missing published crate hard-fails

- **WHEN** crates.io has no published crate for the target PV
- **THEN** the unit hard-fails naming the endpoint and PV
- **AND** the program does not fall back to GitTag provenance or the GitHub tag archive

#### Scenario: Published lock drives the pack set

- **WHEN** pycargoebuild succeeds for a CratesIo unit of `biodiff` at PV `1.2.1`
- **THEN** the pack parses `biodiff-1.2.1/Cargo.lock`
- **AND** the packed tarball includes the published workspace-member crates `hexagex-0.2.3` and `biodiff-wfa2-sys-2.3.5`

#### Scenario: Name divergence hard-fails

- **WHEN** the published crate’s package name differs from the overlay package name PN
- **THEN** the unit hard-fails naming both names before ebuild or Manifest mutation

#### Scenario: pycargoebuild runs against the unpacked crate

- **WHEN** CratesIo materialize runs for `biodiff` at PV `1.2.1` and pycargoebuild succeeds
- **THEN** pycargoebuild ran against the unpacked `biodiff-1.2.1/` directory (a published crate, which carries `[package]` and no `[workspace]` table)
- **AND** that invocation included `--use-crate-tarball` and did not include `-c`, `--crate-tarball`, `--no-write-crate-tarball`, `-u`, `-w`, `--write-crate-tarball`, `-C`, or `--fill-crates`

### Requirement: Cargo provenance coherence

Apply-time content checks SHALL enforce provenance coherence for `DepsAndAssets` Cargo packages: the policy provenance, the ebuild primary source line form, and the materialize/pack provenance SHALL agree. Provenance `CargoGitTag` and `CargoGitTagGenerateLock` require a primary `github.com/…/archive/` source line; provenance `CargoCratesIo` requires the canonical crates.io download source line. A mismatch SHALL hard-fail the package before ebuild, Manifest, asset-publication, or commit mutation, naming the policy provenance and the observed source form.

#### Scenario: Coherent CratesIo ebuild admitted

- **WHEN** apply assesses a biodiff ebuild whose primary source line is the crates.io download distfile and policy provenance is `CargoCratesIo`
- **THEN** the coherence check passes and apply proceeds

#### Scenario: Coherence mismatch hard-fails before commit

- **WHEN** a biodiff ebuild carries a GitHub archive source line while policy provenance is `CargoCratesIo` (or the reverse mismatch)
- **THEN** apply hard-fails the package naming the expected and observed source form, before Manifest, assets publication, or commit

#### Scenario: Lockless Git tag admits a GitHub archive

- **WHEN** apply assesses a `dev-util/cargo-llvm-cov` ebuild whose primary source line is a `github.com/…/archive/` line and policy provenance is `CargoGitTagGenerateLock`
- **THEN** the coherence check passes and apply proceeds

#### Scenario: Lockless Git tag rejects a crates.io primary source

- **WHEN** a `dev-util/cargo-llvm-cov` ebuild's primary source line is the crates.io download distfile while policy provenance is `CargoGitTagGenerateLock`
- **THEN** apply hard-fails the package naming the expected and observed source form, before Manifest, assets publication, or commit

### Requirement: pycargoebuild failure summary

When `pycargoebuild` exits non-zero on a full-path Cargo unit, the hard-fail message SHALL begin with `pycargoebuild failed` and the process exit code. Each captured stdout or stderr line that contains `error` in any letter case SHALL follow, stderr lines before stdout lines, indented four spaces. The message SHALL name `pycargoebuild.log` in that unit directory. Captured lines that lack that substring SHALL be absent from the message.

#### Scenario: Download failure quotes error lines

- **WHEN** full-path Cargo materialize runs `pycargoebuild` and the process exits `1`, and stderr contains, in order, a `!!! Section` line, aria2 `NOTICE` lines, `[ERROR] CUID#31 - Download aborted.`, a `URI=` line, `Failed to resolve the hostname github.com, cause: Temporary failure in name resolution`, and a `CalledProcessError` line that reports status `19`
- **THEN** the hard-fail message begins with `pycargoebuild failed` and exit code `1`
- **AND** the `[ERROR]` line and the `CalledProcessError` line appear in the message, each indented four spaces, with the `[ERROR]` line first
- **AND** the message names `pycargoebuild.log` in the unit directory and includes that unit directory's absolute path
- **AND** the message contains neither `NOTICE`, nor `!!! Section`, nor `Failed to resolve`

#### Scenario: Checksum failure quotes the exception line

- **WHEN** `pycargoebuild` exits non-zero and stderr is aria2 `NOTICE` lines, then `ChecksumMismatchError: Checksum mismatch for /work/distdir/serde-1.0.200.crate`, then a `current:` line, then an `expected:` line
- **THEN** the message includes that `ChecksumMismatchError` line indented four spaces
- **AND** the message contains neither `NOTICE`, nor `current:`, nor `expected:`

#### Scenario: Stdout matches follow stderr matches

- **WHEN** `pycargoebuild` exits non-zero, stderr contains `[ERROR] Download aborted.`, and stdout contains `tool error on stdout`
- **THEN** the indented `[ERROR]` line appears before the indented stdout line

#### Scenario: No error substring leaves no quote

- **WHEN** `pycargoebuild` exits non-zero and the captured output is only `materialize session is not running`
- **THEN** the message begins with `pycargoebuild failed` and the process exit code
- **AND** the message contains no four-space indented transcript line
- **AND** the message names `pycargoebuild.log` in the unit directory

### Requirement: pycargoebuild failure transcript file

On that non-zero exit the program SHALL write `pycargoebuild.log` in the unit directory with the full stdout and stderr. A successful `pycargoebuild` SHALL leave no such file. When the log cannot be written, the hard-fail message SHALL say so and SHALL still omit captured lines that lack the `error` substring.

#### Scenario: Log keeps lines the message omits

- **WHEN** `pycargoebuild` exits non-zero and stderr contains a `NOTICE` line, a `Failed to resolve the hostname github.com` line, and a `CalledProcessError` line
- **THEN** `pycargoebuild.log` in the unit directory contains all three lines

#### Scenario: Success leaves no log

- **WHEN** `pycargoebuild` exits zero for a full-path Cargo unit
- **THEN** that unit directory does not contain `pycargoebuild.log`

#### Scenario: Unwritable log stays a short message

- **WHEN** `pycargoebuild` exits non-zero, stderr contains a `NOTICE` line and an `[ERROR]` line, and `pycargoebuild.log` cannot be created in the unit directory
- **THEN** the hard-fail message reports that the log was not written
- **AND** the `[ERROR]` line appears indented four spaces
- **AND** the message does not contain the `NOTICE` line

### Requirement: cargo-update policy

The hardcoded policy map SHALL set `dev-util/cargo-update` to `DepsAndAssets` Cargo with provenance `CargoCratesIo`, GitHub source `nabijaczleweli`/`cargo-update`, tag prefix `v`, no lock subdirectory, and no package subdirectory. The runtime-lane arch allowlist SHALL be empty, admitting every discovered runtime arch.

#### Scenario: Policy lookup

- **WHEN** policy is resolved for `dev-util/cargo-update`
- **THEN** the technique is `DepsAndAssets` Cargo with provenance `CargoCratesIo`
- **AND** the source is GitHub `nabijaczleweli`/`cargo-update` with tag prefix `v`
- **AND** there is no lock subdirectory and no package subdirectory
- **AND** the runtime-lane arch allowlist is empty

### Requirement: cargo-update donor body survives Cargo rewrite

A Cargo rewrite of `dev-util/cargo-update` SHALL preserve `IUSE`, `REQUIRED_USE`, `RESTRICT`, conditional dependencies, the system-versus-vendored build selection, the install of both programs and the optional man pages, `src_test`, and `QA_FLAGS_IGNORED`. The rewrite SHALL still update the PV filename, `KEYWORDS`, `RUST_MIN_VER`, `CRATES`, the generated crate-license block, and the assets `SRC_URI`.

#### Scenario: Bump keeps the USE contract

- **WHEN** apply rewrites the `22.1.0` donor into PV `22.1.1`
- **THEN** the new ebuild still declares `+system-openssl`, `+system-libgit2`, `+system-libcurl`, `+libsecret`, `+man`, and `test`
- **AND** `REQUIRED_USE` is still `system-libcurl? ( system-openssl )`
- **AND** the install still provides `/usr/bin/cargo-install-update` and `/usr/bin/cargo-install-update-config`
- **AND** the primary source line remains the crates.io download for `${PV}`

### Requirement: cargo-outdated policy

The hardcoded policy map SHALL set `dev-util/cargo-outdated` to `DepsAndAssets` Cargo with provenance `CargoCratesIo`, GitHub source `kbknapp`/`cargo-outdated`, tag prefix `v`, no lock subdirectory, and no package subdirectory. The runtime-lane arch allowlist SHALL be empty, admitting every discovered runtime arch.

#### Scenario: Policy lookup

- **WHEN** policy is resolved for `dev-util/cargo-outdated`
- **THEN** the technique is `DepsAndAssets` Cargo with provenance `CargoCratesIo`
- **AND** the source is GitHub `kbknapp`/`cargo-outdated` with tag prefix `v`
- **AND** there is no lock subdirectory and no package subdirectory
- **AND** the runtime-lane arch allowlist is empty

### Requirement: cargo-outdated donor body survives Cargo rewrite

A Cargo rewrite of `dev-util/cargo-outdated` SHALL preserve `IUSE`, `REQUIRED_USE`, `RESTRICT`, conditional dependencies, the system-versus-bundled build selection, the program install, `src_test`, and `QA_FLAGS_IGNORED`. The rewrite SHALL still update the PV filename, `KEYWORDS`, `RUST_MIN_VER`, `CRATES`, the generated crate-license block, and the assets `SRC_URI`.

#### Scenario: Bump keeps the USE contract

- **WHEN** apply rewrites the `0.18.0` donor into PV `0.19.0`
- **THEN** the new ebuild still declares `+system-openssl`, `+system-libcurl`, `+system-libgit2`, `+system-libssh2`, `+system-zlib`, `+system-sqlite`, `+libsecret`, and `test`
- **AND** `REQUIRED_USE` still holds all four fence rules, across its original lines
- **AND** `QA_FLAGS_IGNORED` still names `/usr/bin/cargo-outdated`
- **AND** the primary source line remains the crates.io download for `${PV}`

### Requirement: Crate staging checks every registry crate before extracting

Before extracting any crate, manager crates pack SHALL check every lock-listed registry crate against the temporary distdir. When one or more are absent, pack SHALL hard-fail without extracting any crate, and SHALL report every absent crate in lock order as specified by the crate staging failure summary and crate staging failure transcript file requirements.

#### Scenario: Missing crates stop pack before extraction

- **WHEN** `Cargo.lock` lists registry crates `a-1.0.0`, `b-2.0.0`, and `c-3.0.0`, and `a-1.0.0.crate` and `c-3.0.0.crate` are absent from the distdir
- **THEN** pack hard-fails
- **AND** no crate is extracted into the stage tree
- **AND** the failure reports both `a-1.0.0.crate` and `c-3.0.0.crate`, with `a-1.0.0.crate` first

#### Scenario: All crates present proceeds to extraction

- **WHEN** every lock-listed registry crate is present in the distdir
- **THEN** pack proceeds to extract the crates

### Requirement: Crate staging uses one builder invocation

Manager crates pack SHALL extract all lock-listed registry crates through a single builder process invocation, which runs in the materialize container on the full path. That invocation SHALL run at most the resolved `--jobs` value of crate extracts concurrently, and SHALL attempt every crate even when some fail.

#### Scenario: Many crates, one invocation

- **WHEN** pack stages 890 registry crates
- **THEN** exactly one builder process invocation performs crate extraction

#### Scenario: Concurrency follows jobs

- **WHEN** pack stages crates with resolved `--jobs` value `4`
- **THEN** the extraction invocation runs at most 4 crate extracts at once

#### Scenario: A failing crate does not stop the others

- **WHEN** the second of five lock-listed crates fails to extract
- **THEN** the other four crates are still extracted

### Requirement: Crate staging reports every extract failure in lock order

When any crate fails to stage, pack SHALL hard-fail and SHALL report every failing crate in `Cargo.lock` order, whatever order the extracts finished in. A crate fails to stage when its extract exits non-zero, or when it exits zero but no `cargo_home/gentoo/{name}-{version}/` directory exists afterward.

#### Scenario: Failures listed in lock order

- **WHEN** lock-listed crates `a-1.0.0`, `b-2.0.0`, and `c-3.0.0` are staged, and `c-3.0.0` fails to extract before `a-1.0.0` fails to extract
- **THEN** pack hard-fails
- **AND** the reported failures list `a-1.0.0.crate` before `c-3.0.0.crate`

#### Scenario: Missing crate directory counts as a failure

- **WHEN** the extract of `b-2.0.0.crate` exits zero but `cargo_home/gentoo/b-2.0.0/` does not exist afterward
- **THEN** pack hard-fails and reports `b-2.0.0.crate` as a staging failure

### Requirement: Crate staging failure summary

A crate staging hard-fail message SHALL begin with `cargo crates pack failed:`. It SHALL state the number of failing crates and SHALL name the first failing crate in lock order. For an extract failure it SHALL include the first line of that crate's extract error output. It SHALL name `crate-staging.log` in the unit directory, including that unit directory's absolute path.

#### Scenario: Extract failures summarized

- **WHEN** two crates fail to extract, the first in lock order being `a-1.0.0.crate` with extract error output whose first line is `gzip: stdin: not in gzip format`
- **THEN** the message begins with `cargo crates pack failed:`
- **AND** the message states 2 failing crates
- **AND** the message names `a-1.0.0.crate` and includes `gzip: stdin: not in gzip format`
- **AND** the message names `crate-staging.log` and the unit directory's absolute path

#### Scenario: Missing crates summarized

- **WHEN** three registry crates are absent from the distdir, the first in lock order being `a-1.0.0.crate`
- **THEN** the message begins with `cargo crates pack failed:`
- **AND** the message states 3 missing crates and names `a-1.0.0.crate`
- **AND** the message names `crate-staging.log` in the unit directory

### Requirement: Crate staging failure transcript file

On a crate staging hard-fail the program SHALL write `crate-staging.log` in the unit directory. It SHALL list every failing crate in lock order with its crate filename, the failure kind (missing, extract, or no directory), and, for an extract failure, its full extract error output. A successful pack SHALL leave no such file. When the log cannot be written, the hard-fail message SHALL say so.

#### Scenario: Log lists every failure

- **WHEN** crates `a-1.0.0` and `c-3.0.0` fail to extract and `b-2.0.0` produces no crate directory
- **THEN** `crate-staging.log` in the unit directory lists `a-1.0.0.crate`, `b-2.0.0.crate`, and `c-3.0.0.crate` in that order, each with its failure kind
- **AND** each extract failure entry contains that crate's full extract error output

#### Scenario: Log lists every missing crate

- **WHEN** pack hard-fails because `a-1.0.0.crate` and `c-3.0.0.crate` are absent from the distdir
- **THEN** `crate-staging.log` lists both crates as missing, `a-1.0.0.crate` first

#### Scenario: Success leaves no log

- **WHEN** crate staging and pack succeed for a full-path Cargo unit
- **THEN** that unit directory does not contain `crate-staging.log`

#### Scenario: Unwritable log still fails clearly

- **WHEN** a crate fails to extract and `crate-staging.log` cannot be created in the unit directory
- **THEN** the hard-fail message reports that the log was not written
- **AND** the message still names the first failing crate

### Requirement: Crates archive independent of extraction order

The bytes of `{pn}-{pv}-crates.tar.xz` SHALL depend only on the staged crate contents and checksum files, not on the order in which concurrent extracts finished.

#### Scenario: Different completion order, same archive

- **WHEN** the same lock and distdir are packed twice and the crate extracts finish in different orders
- **THEN** both runs produce byte-identical `{pn}-{pv}-crates.tar.xz` files

### Requirement: Crate staging progress line

When activity indicators are enabled and pack stages N registry crates with N at least 1, the package's progress row SHALL show `staging N crates` once, before extraction begins, using `staging 1 crate` when N is 1. Pack SHALL then show `crates pack` when archive creation starts. With no registry crates, no staging status SHALL be shown.

#### Scenario: Many crates

- **WHEN** pack stages 890 registry crates
- **THEN** the progress row shows `staging 890 crates` once, followed by `crates pack`

#### Scenario: One crate

- **WHEN** pack stages a single registry crate
- **THEN** the progress row shows `staging 1 crate`, followed by `crates pack`

#### Scenario: No registry crates

- **WHEN** `Cargo.lock` lists no registry crates with checksums
- **THEN** the progress row shows no staging status before `crates pack`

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

### Requirement: sccache policy

The hardcoded policy map SHALL set `dev-util/sccache` to `DepsAndAssets` Cargo with provenance `CargoCratesIo`, GitHub source `mozilla`/`sccache`, tag prefix `v`, no lock subdirectory, and no package subdirectory. The runtime-lane arch allowlist SHALL be exactly `amd64`, `arm64`, `ppc64`, and `loong`.

#### Scenario: Policy lookup

- **WHEN** policy is resolved for `dev-util/sccache`
- **THEN** the technique is `DepsAndAssets` Cargo with provenance `CargoCratesIo`
- **AND** the source is GitHub `mozilla`/`sccache` with tag prefix `v`
- **AND** there is no lock subdirectory and no package subdirectory
- **AND** the runtime-lane arch allowlist is `amd64`, `arm64`, `ppc64`, `loong`

### Requirement: sccache donor body survives Cargo rewrite

A Cargo rewrite of `dev-util/sccache` SHALL preserve `IUSE`, `RESTRICT`, conditional dependencies, the backend and distributed feature selection, the system-versus-bundled zstd selection, the install of the program, shims, and services, `src_test` with its skip list, and `QA_FLAGS_IGNORED`. It SHALL NOT touch files under the package `files/` directory.

#### Scenario: Bump keeps the USE contract

- **WHEN** apply rewrites the `0.20.0` donor into PV `0.20.1`
- **THEN** the new ebuild still declares every backend flag, `dist-client`, `dist-server`, `+system-zstd`, `symlink`, and `test`
- **AND** the install still provides `/usr/bin/sccache`
- **AND** the primary source line remains the crates.io download for `${PV}`

#### Scenario: Service files untouched

- **WHEN** the rewrite completes
- **THEN** the files under `dev-util/sccache/files/` are byte-identical to before the rewrite

### Requirement: sccache rewrite refreshes generated fields

A Cargo rewrite of `dev-util/sccache` SHALL still update the PV filename, `KEYWORDS`, `RUST_MIN_VER`, `CRATES`, the generated crate-license block, and the assets `SRC_URI`. `KEYWORDS` SHALL stay within the policy arch allowlist.

#### Scenario: Keywords stay inside the allowlist

- **WHEN** the rewrite recomputes `KEYWORDS` for PV `0.20.1`
- **THEN** every keyword is one of `~amd64`, `~arm64`, `~loong`, `~ppc64`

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

### Requirement: Undecidable target tables count only for local crates

A `[target]` table whose condition or target name the program cannot evaluate SHALL make the candidate incomplete only when an enabled dependency in it is a crate at a path in the same repository, directly or through `[workspace.dependencies]`. Every other dependency in such a table SHALL be ignored. The incomplete reason SHALL name the condition or target name and the manifest that has it. This applies to the tag-floor walk and to the source-tree harvest.

#### Scenario: Registry crate behind an unknown condition

- **WHEN** the policy package declares `rust-version = "1.97"` and its table `cfg(all(target_env = "musl", target_pointer_width = "64"))` holds only `mimalloc` from crates.io
- **THEN** the candidate is complete and the planned tag floor is `1.97.0`

#### Scenario: Local crate behind an unknown condition

- **WHEN** a path crate is reachable only through `cfg(target_pointer_width = "64")`
- **THEN** the candidate is incomplete
- **AND** the reason names that condition and the manifest that has the table

#### Scenario: Workspace dependency behind an unknown condition

- **WHEN** a table with an unknown condition has `helper = { workspace = true }`, and `[workspace.dependencies]` gives `helper` a path
- **THEN** the candidate is incomplete

#### Scenario: Workspace dependency from the registry

- **WHEN** a table with an unknown condition has `libc = { workspace = true }`, and `[workspace.dependencies]` gives `libc` only a version
- **THEN** that table does not make the candidate incomplete

#### Scenario: Optional local crate that is not enabled

- **WHEN** a table with an unknown condition holds only an optional path crate that no enabled feature turns on
- **THEN** that table does not make the candidate incomplete

### Requirement: Cargo condition forms that Cargo accepts

The Cargo tag-floor walk and the source-tree harvest SHALL evaluate a `cfg` condition whose `any`, `all` or `not` list ends with a comma like the same condition without that comma. `cfg(true)` SHALL hold for every family and `cfg(false)` for none.

#### Scenario: Comma at the end of the list

- **WHEN** a path crate that declares `1.93` is reachable only through `cfg(any(unix,))` and the rest of the active set declares `1.91`
- **THEN** the candidate is complete and the planned tag floor is `1.93.0`

#### Scenario: Condition that never holds

- **WHEN** a path crate that declares `1.99` is reachable only through `cfg(false)` and the rest of the active set declares `1.91`
- **THEN** the candidate is complete and the planned tag floor is `1.91.0`
