# Spec Delta

## ADDED Requirements

### Requirement: Unreadable newer versions are skipped

A candidate version is unreadable when the file that states its runtime requirement is absent at its tag (HTTP 404), or states no requirement that the ecosystem's rules can read. When a candidate that is not in the overlay is unreadable, planning SHALL skip it and go on to older candidates. This applies to every `DepsAndAssets` ecosystem: Go, Npm, Bun, Cargo, Sbcl, Uv and Pdm. A file that an ecosystem requires or that is malformed SHALL still fail the plan where that ecosystem says so.

#### Scenario: Newest version is unreadable

- **WHEN** the overlay has 1.0, upstream has 1.1 and 1.2, the requirement of 1.2 cannot be read, and 1.1 fits every lane
- **THEN** `outdated` offers 1.1 and `update` applies 1.1

#### Scenario: Npm range that cannot be read

- **WHEN** the newest version of `dev-util/openspec` has `engines.node` `*` and the version before it has `>=20.19.0`
- **THEN** planning selects the version before it instead of failing the package

#### Scenario: Required lock is missing

- **WHEN** the newest tag of a `DepsAndAssets Uv` package has no `uv.lock`
- **THEN** the package fails as `uv-deps-assets` specifies

### Requirement: An unreadable overlay version fails the plan

When planning reads the requirement of a version that is in the overlay and that version is unreadable, planning for that package SHALL fail with an error that names the version and the reason. The program SHALL NOT add, change or remove that package's ebuilds in that run. An overlay version that planning does not need to read SHALL NOT fail the plan. `rebuild` SHALL fail only that version.

#### Scenario: Working ebuild is not removed

- **WHEN** the overlay has 1.3 and 1.2, nothing newer exists, and the requirement of 1.3 cannot be read
- **THEN** `update` fails the package with an error that names 1.3 and the reason
- **AND** both ebuilds remain in the overlay

#### Scenario: Newer versions fill every lane

- **WHEN** the overlay has 1.2, its requirement cannot be read, and upstream's 1.3 fits every lane
- **THEN** planning selects 1.3 without reading 1.2, and 1.2 is removed as for any other bump

#### Scenario: Rebuild with one unreadable version

- **WHEN** `rebuild` selects 1.3 and 1.2, the requirement of 1.3 cannot be read, and 1.2 fits a lane
- **THEN** 1.3 fails and 1.2 is still rebuilt

### Requirement: Skipped unreadable versions are reported

`outdated` and `update` SHALL log one warning for each package with skipped unreadable versions, also when its plan then fails. The warning SHALL name the package, the newest such version, why its requirement could not be read, and how many more versions were skipped for being unreadable. Each of those SHALL be logged at info level with its own reason. These messages SHALL NOT change the exit status.

#### Scenario: One version

- **WHEN** `outdated` skips only 2.4.0 of `dev-util/beads` because its tag has no `go.mod`
- **THEN** one warning names `dev-util/beads`, 2.4.0 and the missing `go.mod`
- **AND** the exit status is `0`

#### Scenario: Many versions

- **WHEN** 27 versions of `dev-util/codex` are unreadable and 0.180.0 is the newest
- **THEN** one warning names 0.180.0, its reason, and 26 more
- **AND** with `-v`, 26 info messages name the others and their reasons

#### Scenario: Version between two lanes

- **WHEN** 1.4 fills the tilde lanes, 1.3 is unreadable, and 1.2 fills the plain lanes
- **THEN** a warning names 1.3

#### Scenario: Package planned twice

- **WHEN** `outdated` plans a Bun package against the current and the next `dev-lang/bun-bin`, and both plans skip the same version
- **THEN** that version is reported once

## MODIFIED Requirements

### Requirement: Cargo incomplete tag coverage is not a parseable requirement

For `DepsAndAssets Cargo`, a candidate whose tag-floor discovery is incomplete as specified by `cargo-crates-assets` SHALL NOT be a parseable runtime requirement. That candidate SHALL be unreadable: planning SHALL skip it when it is not in the overlay and fail when it is, as for an unparseable `go.mod`, and SHALL NOT substitute `"0.0.0"` for incompleteness. A later complete candidate MAY still fill the lane. Complete discovery with no declared rust-version MAY still use the selection-only `"0.0.0"` fallback. Operational fetch or parse failure SHALL still fail planning rather than skip the candidate.

#### Scenario: Incomplete newest candidate is skipped

- **WHEN** the newest Cargo candidate, which is not in the overlay, is incomplete because an in-tree path dependency Cargo.toml is missing, and an older candidate completes with tag floor `1.85.0` under the lane ceiling
- **THEN** that lane may select the older candidate and SHALL NOT select the incomplete newest PV as requirement `0.0.0`

#### Scenario: Complete absence still uses the zero fallback

- **WHEN** a Cargo candidate’s active local set is fully resolved and no package declares rust-version
- **THEN** lane selection MAY use `0.0.0` for that candidate
