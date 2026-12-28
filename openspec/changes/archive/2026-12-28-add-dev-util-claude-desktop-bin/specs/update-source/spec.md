# Spec Delta

## ADDED Requirements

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

## MODIFIED Requirements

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
