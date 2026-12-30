# update-source Specification

## Purpose

Define how packages obtain upstream version information: the update-source model (GitHub, npm, Http, HttpJson), hardcoded package-to-source mapping, fetching latest version, and listing comparable GitHub versions for runtime-lane planning.

## Requirements

### Requirement: Update source model

The library SHALL model an update source as one of: GitHub (owner, repository, tag prefix), npm (registry package name), Http (primary URL and optional fallback URL returning a plain-text version body), HttpJson (a URL whose body is a JSON object, plus the name of the field that holds the version), or an apt package index (a Debian package name plus one `Packages` index URL per architecture).

#### Scenario: GitHub source fields

- **WHEN** a GitHub update source is constructed for `anomalyco/opencode` with prefix `v`
- **THEN** fetch logic can request that repository's latest release tag and strip the prefix `v` before version parse

#### Scenario: Http source with fallback

- **WHEN** an Http update source has a primary URL and a fallback URL
- **THEN** fetch tries the primary first and uses the fallback only if the primary does not yield a usable version body

#### Scenario: HttpJson reads the named version field

- **WHEN** an HttpJson source names the field `version` and the document is `{"version":"0.61.0","commitSha":"47a9d1df3a7d37aaa53d206ab2d1f9159a336223"}`
- **THEN** the fetched version parses as PV `0.61.0`
- **AND** the surrounding JSON document is not stored as the version

#### Scenario: Apt source fields

- **WHEN** an apt package index source names the package `claude-desktop` and two index URLs
- **THEN** fetch logic reads both indexes and considers only the entries of that package

### Requirement: Hardcoded source overrides

The library SHALL provide a hardcoded map from package key `category/package` to update source as part of each package’s policy entry. Resolution of an update source SHALL use only this hardcoded map. At minimum, `dev-util/grok-build-bin` SHALL map to an Http source for the grok-build stable channel (primary `https://x.ai/cli/stable` with the known GCS fallback). `dev-util/grok-bot-bin` SHALL map to the Cursor stable download feeds `https://api2.cursor.sh/updates/api/download/stable/linux-x64/sand` and `https://api2.cursor.sh/updates/api/download/stable/linux-arm64/sand`, each an HttpJson source whose version field is `version`. `net-analyzer/witen-warden-bin` SHALL map to an Http source whose primary URL is `https://www.witenlabs.com/api/releases/warden/version` and which has no fallback URL. `net-analyzer/caddy-analyzer` SHALL map to GitHub owner `lenny-ts`, repository `caddy-analyzer`, with tag prefix `v`. `media-gfx/photocraft` SHALL map to GitHub owner `storytold`, repository `photocraft`, with tag prefix `v`. `app-office/deckcraft`, `app-office/designcraft`, `app-office/gridcraft`, `app-office/wordcraft`, `app-text/pdfcraft`, `media-gfx/cadcraft`, `media-gfx/figcraft`, `media-gfx/lightcraft`, `media-gfx/vectorcraft`, `media-sound/soundcraft`, `media-video/effectcraft`, and `media-video/filmcraft` SHALL each map to GitHub owner `storytold`, repository equal to the package name, with tag prefix `v`. `media-fonts/craft-fonts` SHALL map to GitHub owner `storytold`, repository `craft-fonts`, with tag prefix `v`. The map SHALL also include explicit sources for all other packages known in the mndz overlay policy set (GitHub, npm, Http, HttpJson, or an apt package index as appropriate).

#### Scenario: Grok-build uses hardcoded Http

- **WHEN** resolving an update source for `dev-util/grok-build-bin`
- **THEN** the hardcoded Http stable-channel source is used

#### Scenario: Grok Bot uses the stable download feeds

- **WHEN** resolving an update source for `dev-util/grok-bot-bin`
- **THEN** the linux-x64 and linux-arm64 stable download feeds are used
- **AND** each feed's version is the JSON field `version`

#### Scenario: Warden uses the version feed

- **WHEN** resolving an update source for `net-analyzer/witen-warden-bin`
- **THEN** the Http source primary URL is `https://www.witenlabs.com/api/releases/warden/version`
- **AND** that source has no fallback URL

#### Scenario: Mapped GitHub package

- **WHEN** resolving an update source for a package whose policy specifies a GitHub source
- **THEN** that GitHub source is returned without reading ebuild text for inference

#### Scenario: Unmapped package has no source

- **WHEN** resolving an update source for a package key absent from the hardcoded map
- **THEN** resolve reports no source for that package

#### Scenario: Caddy analyzer uses the canonical GitHub repository

- **WHEN** resolving an update source for `net-analyzer/caddy-analyzer`
- **THEN** the source is GitHub `lenny-ts/caddy-analyzer` with tag prefix `v`
- **AND** release tag `v0.7.4` parses as PV `0.7.4` using the existing GitHub fetch rules
- **AND** no update source is inferred from the ebuild or the installed binary

#### Scenario: Photocraft uses the storytold GitHub repository

- **WHEN** resolving an update source for `media-gfx/photocraft`
- **THEN** the source is GitHub `storytold/photocraft` with tag prefix `v`
- **AND** release tag `v0.1.1` parses as PV `0.1.1` using the existing GitHub fetch rules
- **AND** a tag that does not parse as a numeric PV is not a comparable version
- **AND** no update source is inferred from the ebuild

#### Scenario: Storytold craft apps use storytold GitHub repositories

- **WHEN** resolving an update source for `app-office/deckcraft`, `app-office/designcraft`, `app-office/gridcraft`, `app-office/wordcraft`, `app-text/pdfcraft`, `media-gfx/cadcraft`, `media-gfx/figcraft`, `media-gfx/lightcraft`, `media-gfx/vectorcraft`, `media-sound/soundcraft`, `media-video/effectcraft`, or `media-video/filmcraft`
- **THEN** each source is GitHub owner `storytold` and repository equal to the package name, with tag prefix `v`
- **AND** a tag that does not parse as a numeric PV is not a comparable version
- **AND** no update source is inferred from the ebuild

#### Scenario: craft-fonts uses the storytold GitHub repository

- **WHEN** resolving an update source for `media-fonts/craft-fonts`
- **THEN** the source is GitHub `storytold/craft-fonts` with tag prefix `v`
- **AND** a tag that does not parse as a numeric PV is not a comparable version
- **AND** no update source is inferred from the ebuild

### Requirement: Fetch latest upstream version

The library SHALL fetch a latest version for a resolved source:

- GitHub: prefer `releases/latest` tag name; if unavailable, fall back to repository tags and select the maximum version after prefix strip using ebuild version ordering
- npm: registry latest metadata version
- Http: response body stripped of surrounding whitespace
- HttpJson: the named field of the JSON object, stripped of surrounding whitespace, parsed as an ebuild version

Optional `GITHUB_TOKEN` from the environment MAY authenticate GitHub API requests. Fetch failures SHALL be reported per package without aborting other packages. For Go tree-lane planning, the library SHALL additionally support listing multiple comparable GitHub versions as specified in the list-comparable requirement; non-Go latest-only flows MAY continue to use only the single latest fetch.

#### Scenario: GitHub releases latest

- **WHEN** fetching a GitHub source whose repository has a latest release tag `v2.1.10` and prefix `v`
- **THEN** the resulting version parses as PV `2.1.10`

#### Scenario: npm latest

- **WHEN** fetching Npm source `@fission-ai/openspec` and the registry latest version is `1.5.0`
- **THEN** the resulting version parses as PV `1.5.0`

#### Scenario: Http primary success

- **WHEN** the Http primary URL returns body `0.2.93`
- **THEN** the resulting version parses as PV `0.2.93` without calling the fallback

#### Scenario: HttpJson field is the version

- **WHEN** an HttpJson feed returns `{"version":"0.61.0","commitSha":"abc"}`
- **THEN** the resulting version parses as PV `0.61.0`

#### Scenario: Grok Bot arches disagree

- **WHEN** the linux-x64 feed version is `0.62.0` and the linux-arm64 feed version is `0.61.0`
- **THEN** the fetched version of `dev-util/grok-bot-bin` is PV `0.61.0`

#### Scenario: Per-package fetch error

- **WHEN** fetch for one package fails with an HTTP error
- **THEN** that package is reported as an error outcome and other packages continue to be checked

### Requirement: List comparable GitHub versions

For a GitHub update source, the library SHALL be able to list comparable package versions by retrieving repository tags and/or releases (with pagination as needed), stripping the configured tag prefix, parsing ebuild-style numeric versions, and returning the set of comparable versions ordered by PV comparison. This list capability SHALL be available to the Go tree-lane planner in addition to the existing single “latest” fetch. Non-comparable or empty-after-strip tags SHALL be omitted. Optional `GITHUB_TOKEN` MAY authenticate requests as for latest fetch.

#### Scenario: Multiple versions returned

- **WHEN** a GitHub repository has tags `v0.80.0`, `v0.82.0`, and `v0.84.0` with prefix `v`
- **THEN** the version list includes numeric PVs `0.80.0`, `0.82.0`, and `0.84.0`

#### Scenario: Prefix strip on list

- **WHEN** tags use prefix `bun-v` and a tag is `bun-v1.2.3`
- **THEN** the listed version parses as PV `1.2.3`

### Requirement: codex-as-mcp GitHub source

`dev-util/codex-as-mcp` SHALL map to GitHub owner `kky42`, repository `codex-as-mcp`, with tag prefix `v`. Comparable versions SHALL include a tag that parses after that prefix is stripped and a numeric tag that does not start with the prefix. No update source SHALL be inferred from the ebuild.

#### Scenario: Both tag spellings are comparable

- **WHEN** the repository has tags `2026.2.2.1` and `v2026.6.29.1`
- **THEN** the comparable versions include PV `2026.2.2.1` and PV `2026.6.29.1`
- **AND** the source is GitHub `kky42/codex-as-mcp` with tag prefix `v`
- **AND** no update source is inferred from the ebuild

### Requirement: cmake-language-server GitHub source

`dev-util/cmake-language-server` SHALL map to GitHub owner `regen100`, repository `cmake-language-server`, with tag prefix `v`. Comparable versions SHALL include a tag that parses after that prefix is stripped. No update source SHALL be inferred from the ebuild.

#### Scenario: Prefixed tags are comparable

- **WHEN** the repository has tags `v0.1.10` and `v0.1.11`
- **THEN** the comparable versions include PV `0.1.10` and PV `0.1.11`
- **AND** the source is GitHub `regen100/cmake-language-server` with tag prefix `v`
- **AND** no update source is inferred from the ebuild

### Requirement: Kiro CLI bin manifest source

`dev-util/kiro-cli-bin` SHALL map to an HttpJson source whose only URL is `https://desktop-release.q.us-east-1.amazonaws.com/latest/manifest.json` and whose version field is `version`. No update source SHALL be inferred from the ebuild.

#### Scenario: Manifest field is the comparable version

- **WHEN** resolving an update source for `dev-util/kiro-cli-bin`
- **THEN** the source is HttpJson with that single manifest URL and field `version`
- **AND** no update source is inferred from the ebuild

#### Scenario: A missing or non-string version field fails the fetch

- **WHEN** the manifest is missing, is not a JSON object, or its `version` field is missing or not a string
- **THEN** the `dev-util/kiro-cli-bin` fetch is an error

### Requirement: Kiro IDE bin metadata documents

`dev-util/kiro-ide-bin` SHALL map to an HttpJson source whose URLs are `https://prod.download.desktop.kiro.dev/stable/metadata-linux-x64-stable.json` for amd64 and `https://prod.download.desktop.kiro.dev/stable/metadata-linux-arm64-stable.json` for arm64, and whose version field is `currentRelease`. No update source SHALL be inferred from the ebuild.

#### Scenario: Both stable metadata documents are the source

- **WHEN** resolving an update source for `dev-util/kiro-ide-bin`
- **THEN** the source is HttpJson with those two stable metadata URLs and field `currentRelease`
- **AND** neither URL is an insider metadata document
- **AND** no update source is inferred from the ebuild

#### Scenario: Agreeing currentRelease values

- **WHEN** both metadata documents have `currentRelease` `1.4.10`
- **THEN** the comparable version for `dev-util/kiro-ide-bin` is PV `1.4.10`

#### Scenario: Different currentRelease values

- **WHEN** the x64 document's `currentRelease` is `1.4.10` and the arm64 document's `currentRelease` is `1.4.5`
- **THEN** the comparable version for `dev-util/kiro-ide-bin` is PV `1.4.5`

#### Scenario: A currentRelease that is no version

- **WHEN** either metadata document is missing or is not a JSON object, or its `currentRelease` is missing, is not a string, or is `latest`
- **THEN** the `dev-util/kiro-ide-bin` fetch is an error

### Requirement: Claude Code bin channel feeds

`dev-util/claude-code-bin` SHALL map to two release channels, in order: `latest`, with Http source `https://downloads.claude.ai/claude-code-releases/latest`, and `stable`, with Http source `https://downloads.claude.ai/claude-code-releases/stable`. Neither has a fallback URL. Each response body, trimmed, is that channel's PV. No update source SHALL be inferred from the ebuild.

#### Scenario: Plain-text channel versions

- **WHEN** the `latest` feed returns `2.1.355` and the `stable` feed returns `2.1.352`
- **THEN** the channel targets are `2.1.355` for `latest` and `2.1.352` for `stable`

#### Scenario: One feed fails

- **WHEN** the `stable` feed returns HTTP 503 or an empty body
- **THEN** the package's check is a fetch error
- **AND** no channel line or apply unit is produced for the package from a partial result

### Requirement: Anthropic key package source is not fetched

`sec-keys/openpgp-keys-anthropic-claude-code` SHALL map to Http source `https://downloads.claude.ai/keys/claude-code.asc` with no fallback. Because its technique is `Unsupported`, neither `outdated` nor `update` SHALL fetch that source.

#### Scenario: No version request

- **WHEN** `outdated` or `update` selects `sec-keys/openpgp-keys-anthropic-claude-code`
- **THEN** no HTTP request is made to `https://downloads.claude.ai/keys/claude-code.asc`

### Requirement: Apt package index version

For an apt package index source, the fetched version SHALL be the newest version that every configured index lists for the named package, by ebuild version ordering. An index lists every published version, in no particular order. An entry of another package, or one whose `Version` does not parse as a numeric PV, SHALL NOT be a candidate.

#### Scenario: Both architectures list the newest version

- **WHEN** both indexes list `20.3155.1` and `20.3155.2`
- **THEN** the fetched version is PV `20.3155.2`

#### Scenario: One architecture is published later

- **WHEN** the amd64 index lists `20.3155.2` and `20.3156.0`, and the arm64 index lists only up to `20.3155.2`
- **THEN** the fetched version is PV `20.3155.2`
- **AND** the package's check is not an error

#### Scenario: Newest entry is not the highest version

- **WHEN** an index's last entry is a backport `19.39161.8` after `19.56994.1`
- **THEN** the fetched version is PV `19.56994.1`

#### Scenario: Entries of other packages

- **WHEN** an index also lists another package with a higher version
- **THEN** that version is ignored

### Requirement: Apt package index errors

A fetch from an apt package index source SHALL be an error for that package when an index cannot be downloaded, when an index has no usable entry for the named package, or when the indexes have no version in common. The error SHALL name the index URL, or say that no version is common to all of them. No version SHALL be reported from a partial result.

#### Scenario: One index fails

- **WHEN** the arm64 index returns HTTP 503 after the usual retries
- **THEN** the package's check is a fetch error that names that URL
- **AND** other packages continue to be checked

#### Scenario: Body is not an index

- **WHEN** an index URL returns an HTML page with status 200
- **THEN** the package's check is a fetch error that names that URL

#### Scenario: Nothing in common

- **WHEN** the two indexes share no version of the package
- **THEN** the package's check is a fetch error that says so

### Requirement: Claude Desktop bin apt source

`dev-util/claude-desktop-bin` SHALL map to an apt package index source for the package `claude-desktop`, whose indexes are `https://downloads.claude.ai/claude-desktop/apt/stable/dists/stable/main/binary-amd64/Packages` and `https://downloads.claude.ai/claude-desktop/apt/stable/dists/stable/main/binary-arm64/Packages`. No update source SHALL be inferred from the ebuild.

#### Scenario: Both indexes are the source

- **WHEN** resolving an update source for `dev-util/claude-desktop-bin`
- **THEN** the source is an apt package index for `claude-desktop` with those two URLs
- **AND** no update source is inferred from the ebuild

### Requirement: Feeds for different architectures

When a source has one feed for each architecture, the fetched version SHALL be the newest version that every architecture has. A feed that reports only its current version SHALL count as having that version and every earlier one, so the lowest reported version is the fetched one. A feed that cannot be read SHALL still fail the fetch.

#### Scenario: One architecture is behind

- **WHEN** the amd64 feed reports `1.17.0`, the arm64 feed reports `1.16.0`, and the overlay has `1.15.1`
- **THEN** the package is updated to `1.16.0`

#### Scenario: The overlay already has the common version

- **WHEN** the amd64 feed reports `1.17.0`, the arm64 feed reports `1.16.0`, and the overlay has `1.16.0`
- **THEN** the package needs no work

#### Scenario: One feed fails

- **WHEN** the amd64 feed reports `1.17.0` and the arm64 feed answers with an HTTP error
- **THEN** the fetch is an error

### Requirement: A version that waits for an architecture is named

When a feed reports a newer version than the fetched one, `outdated` and `update` SHALL log one warning for the package. It SHALL name the fetched version and the newest version of each architecture. The warning SHALL NOT make the check, the package or the run fail.

#### Scenario: Waiting for arm64

- **WHEN** `dev-util/grok-bot-bin` is at `1.16.0`, the amd64 feed reports `1.17.0` and the arm64 feed reports `1.16.0`
- **THEN** the log has `dev-util/grok-bot-bin: using 1.16.0 until every architecture has a newer version (amd64 1.17.0, arm64 1.16.0)`
- **AND** the exit status is the same as without the difference

#### Scenario: Apt index

- **WHEN** the amd64 index of `dev-util/claude-desktop-bin` lists `20.3156.0` and the arm64 index lists only up to `20.3155.2`
- **THEN** the log has the same warning with these versions
