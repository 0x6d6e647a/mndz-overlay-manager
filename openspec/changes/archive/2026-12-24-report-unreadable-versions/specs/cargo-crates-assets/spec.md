# Spec Delta

## ADDED Requirements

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

## MODIFIED Requirements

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
