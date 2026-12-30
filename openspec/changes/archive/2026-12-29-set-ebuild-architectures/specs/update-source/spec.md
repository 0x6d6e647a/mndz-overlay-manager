# Spec Delta

## ADDED Requirements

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

## MODIFIED Requirements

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

## REMOVED Requirements

### Requirement: Kiro IDE bin metadata source

**Reason**: Two documents with different versions are no longer an error.

**Migration**: "Kiro IDE bin metadata documents" keeps the source and its other rules. "Feeds for different architectures" gives the version.
