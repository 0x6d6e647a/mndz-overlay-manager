# Spec Delta

## ADDED Requirements

### Requirement: Ebuilds may carry an assets revision

An ebuild MAY set `ASSETS_REV` to a Gentoo revision suffix such as `-r1`. Its package-owned assets URLs and every use of those file names SHALL then include it. Lookup, reuse, publication and Manifest checks for that version SHALL use the release tag and file names with that revision. An ebuild without `ASSETS_REV` SHALL use the names without one. Any other value SHALL fail that version.

#### Scenario: Packaging fix after a rebuild

- **WHEN** `opencode-2.6.7-r1` has `ASSETS_REV="-r1"` and `update` writes `-r2` for a keyword change
- **THEN** `-r2` keeps `ASSETS_REV="-r1"` and reuses release `opencode-2.6.7-r1`

#### Scenario: Unpack step names the asset

- **WHEN** `rebuild` writes an ebuild whose unpack step names `${P}-deps.tar.xz`
- **THEN** the written step names `${P}${ASSETS_REV}-deps.tar.xz`

#### Scenario: Frozen or malformed revision

- **WHEN** an ebuild sets `ASSETS_REV="_p1"`
- **THEN** the version fails, and the message names the value

### Requirement: A new version drops the assets revision

When `update` writes a new PV from an ebuild that has an assets revision, the new ebuild SHALL NOT contain `ASSETS_REV`, and its assets SHALL use the names without a revision.

#### Scenario: Bump after a rebuild

- **WHEN** `update` writes `opencode-2.6.8` from `opencode-2.6.7-r1`
- **THEN** the new ebuild has no `ASSETS_REV` and its assets release is `opencode-2.6.8`

## MODIFIED Requirements

### Requirement: Distfile naming by ecosystem kind

For a package name PN and version PV (without revision), the program SHALL name Go vendor distfiles `{pn}-{pv}-vendor.tar.xz`, npm/Bun dependency distfiles `{pn}-{pv}-deps.tar.xz`, Cargo crates distfiles `{pn}-{pv}-crates.tar.xz`, Sbcl/Autolith dependency distfiles `{pn}-{pv}-deps.tar.xz`, Uv dependency distfiles `{pn}-{pv}-deps.tar.xz`, and Pdm dependency distfiles `{pn}-{pv}-deps.tar.xz`. Names SHALL use the overlay package name (PN), never an npm scope segment or a Cargo.toml package name that differs from PN. Release tags SHALL be `{pn}-{pv}` for all ecosystems. For an ebuild with an assets revision, `{pv}` in these names and tags SHALL be the PV followed by that revision.

#### Scenario: openspec deps name

- **WHEN** publishing assets for package `openspec` at PV `1.4.2`
- **THEN** the distfile basename is `openspec-1.4.2-deps.tar.xz`

#### Scenario: crush vendor name unchanged

- **WHEN** publishing assets for package `crush` at PV `0.84.0`
- **THEN** the distfile basename is `crush-0.84.0-vendor.tar.xz`

#### Scenario: mise crates name

- **WHEN** publishing assets for package `mise` at PV `2026.7.5`
- **THEN** the distfile basename is `mise-2026.7.5-crates.tar.xz`

#### Scenario: autolith deps name

- **WHEN** publishing assets for package `autolith` at PV `0.18.0`
- **THEN** the distfile basename is `autolith-0.18.0-deps.tar.xz`

#### Scenario: Uv deps name

- **WHEN** publishing assets for package `codex-as-mcp` at PV `2026.2.2.1`
- **THEN** the distfile basename is `codex-as-mcp-2026.2.2.1-deps.tar.xz`

#### Scenario: Pdm deps name

- **WHEN** publishing assets for package `cmake-language-server` at PV `0.1.10`
- **THEN** the distfile basename is `cmake-language-server-0.1.10-deps.tar.xz`

#### Scenario: Assets revision in the names

- **WHEN** publishing assets for package `opencode` at PV `2.6.7` with assets revision `-r1`
- **THEN** the distfile basename is `opencode-2.6.7-r1-deps.tar.xz` and the release tag is `opencode-2.6.7-r1`

### Requirement: Uniform planned adequacy and path evaluation

For a planned `DepsAndAssets` PV, the program SHALL use one content-assessment rule over the plan's selected upstream requirement snapshot and one canonical local ebuild. The assessment SHALL cover ebuild presence, parameterized asset SRC_URI content, planned KEYWORDS, the ecosystem runtime field, and exact Manifest `DIST` filename presence for every required primary and companion distfile. Given the same plan snapshot and overlay state, `outdated`, update planning, and the direct plan-and-apply entry SHALL produce the same needs-work result. Production apply SHALL consume the update plan's content result without independently reclassifying it; for Cargo it SHALL also consume the selected tag-floor snapshot without another tagged Cargo.toml fetch. This requirement does not prohibit existing write-time requirement fetches for other ecosystems.

Parameterized asset SRC_URI SHALL mean package-owned assets-repository release download URLs only. The assets repository is `{owner}/{repo}` parsed from `assets-path` `origin` as specified by `assets-publish`. The download marker is `{repo}/releases/download/`. A release tag after that marker is package-owned when it contains `${PV}` or starts with `{pn}-`. Those tags, and filenames under them that start with `{pn}-`, SHALL use `${PV}` (not a frozen overlay package version), followed by `${ASSETS_REV}` when the ebuild has an assets revision. Assets-host tags that are not package-owned are a different version axis: they SHALL NOT be rewritten to `{pn}-${PV}`, and their lack of `${PV}` SHALL NOT by itself make the PV need work. Non-assets `SRC_URI` entries (no assets-repo release download marker for that `{repo}`) remain out of this check. Write and check SHALL use the same ownership test. The program SHALL NOT treat a different GitHub repository’s release URLs as assets-host URLs solely because they contain `releases/download/`.

The planned assessment SHALL distinguish PVs that need work from PVs that must use full-path materialization. A PV that cannot derive an ecosystem-required reuse write value from its plan snapshot and canonical template SHALL be in both sets. Incomplete Cargo tag-floor coverage SHALL NOT produce a reuse-write floor and SHALL NOT select that PV as a lane target. Release-asset presence SHALL NOT override forced-full status.

A planned PV SHALL be classified as release-asset reuse only when it is not forced full and every required primary and companion basename has a usable release asset. `[assets reusable]` SHALL describe that complete unit-wide condition, not primary-only or partial reuse. An absent release tag SHALL permit full materialization. If a release tag exists but any required asset is missing, or if a complete release exists for a forced-full PV, update SHALL hard-fail that package before mutation because the manager does not update, replace, or delete existing releases.

A Manifest entry SHALL satisfy adequacy only when its first token is exactly `DIST` and its second token is exactly the required basename. Prefixes, suffixes, sidecars, and substring matches SHALL NOT satisfy another basename. Planning SHALL require exact record presence; apply MAY additionally verify sizes and digests and SHALL reject conflicting duplicate exact records rather than select one arbitrarily.

#### Scenario: Plan and outdated agree on content-only need

- **WHEN** a present planned PV's canonical ebuild needs a content fix for asset URI, KEYWORDS, runtime floor, or a required Manifest record
- **THEN** `outdated` and update planning both classify that PV as needing work from the same assessment

#### Scenario: Production apply consumes the plan content decision

- **WHEN** update planning has recorded needs-work and forced-full sets for a package
- **THEN** production apply uses those sets without an independent content classification
- **AND** Cargo apply does not re-fetch its selected tag floor

#### Scenario: Unknown reuse value forces full

- **WHEN** a needs-work PV cannot derive a required reuse write value from its plan snapshot or canonical template and no release tag exists
- **THEN** planning marks the PV forced full and apply takes the full path

#### Scenario: Companion distfile absence is uniform

- **WHEN** a package's Manifest lacks an exact record for a required companion distfile and its canonical ebuild otherwise matches
- **THEN** `outdated`, update planning, and the direct apply assessment all treat the PV as needing work

#### Scenario: Partial existing release hard-fails update

- **WHEN** a package's primary release asset exists but any required companion release asset is missing
- **THEN** the unit is not reusable, update hard-fails that package before mutation, and output does not claim `[assets reusable]`

#### Scenario: Sidecar does not satisfy exact Manifest basename

- **WHEN** Manifest contains `DIST package-1-models.json.asc ...` but the required basename is `package-1-models.json`
- **THEN** the required companion is still considered missing

#### Scenario: Pin-keyed assets URL is not a package-PV content fix

- **WHEN** a present planned PV's canonical ebuild has a parameterized `{pn}-${PV}` crates (or vendor/deps) assets URL and a second assets-repo URL whose release tag is `rusty-v8-${RUSTY_V8_VER}` (no `${PV}`)
- **THEN** that second URL does not by itself make the PV need work

#### Scenario: Frozen package-owned assets URL still needs work

- **WHEN** a present planned PV's canonical ebuild has `…/{repo}/releases/download/{pn}-1.2.3/{pn}-1.2.3-crates.tar.xz` (or vendor/deps equivalent) with no `${PV}` for the origin `{repo}`
- **THEN** the PV needs work for asset URI parameterization

#### Scenario: Assets revision is adequate

- **WHEN** a present planned PV's canonical ebuild sets `ASSETS_REV="-r1"`, uses `{pn}-${PV}${ASSETS_REV}` in its assets URL, and the Manifest has the matching record
- **THEN** the assets URL and Manifest record do not make the PV need work
