# Spec Delta

## MODIFIED Requirements

### Requirement: kiro-cli-bin policy entry

The canonical hardcoded policy map SHALL include `dev-util/kiro-cli-bin` with HttpJson URL `https://desktop-release.q.us-east-1.amazonaws.com/latest/manifest.json`, version field `version`, technique `GitMvAndManifest`, and the architectures `amd64` and `arm64`. The package SHALL NOT be an overlay wait-edge provider and SHALL NOT be emerged by the materialize image.

#### Scenario: Policy resolution

- **WHEN** policy is resolved for `dev-util/kiro-cli-bin`
- **THEN** the technique is `GitMvAndManifest`
- **AND** the source is that HttpJson manifest URL with field `version`
- **AND** the architectures are `amd64` and `arm64`

#### Scenario: Target does not select a version

- **WHEN** `outdated` or `update` selects `dev-util/kiro-cli-bin`, or the unambiguous bare name `kiro-cli-bin`
- **THEN** both tokens resolve to the same inventory key
- **AND** the remote PV comes from the manifest `version` field
- **AND** the commands do not interpret a supplied version as a CLI version pin

#### Scenario: Not an image or wait-edge provider

- **WHEN** policy is resolved for `dev-util/kiro-cli-bin`
- **THEN** the package is not an overlay wait-edge provider and is not emerged by the materialize image

### Requirement: kiro-ide-bin policy entry

The canonical hardcoded policy map SHALL include `dev-util/kiro-ide-bin` with HttpJson URLs `https://prod.download.desktop.kiro.dev/stable/metadata-linux-x64-stable.json` and `https://prod.download.desktop.kiro.dev/stable/metadata-linux-arm64-stable.json`, version field `currentRelease`, technique `GitMvAndManifest`, and the architectures `amd64` and `arm64`. The package SHALL NOT be an overlay wait-edge provider and SHALL NOT be emerged by the materialize image.

#### Scenario: Policy resolution

- **WHEN** policy is resolved for `dev-util/kiro-ide-bin`
- **THEN** the technique is `GitMvAndManifest`
- **AND** the source is HttpJson on those two stable metadata URLs with field `currentRelease`
- **AND** the architectures are `amd64` and `arm64`

#### Scenario: Target does not select a version

- **WHEN** `outdated` or `update` selects `dev-util/kiro-ide-bin`, or the unambiguous bare name `kiro-ide-bin`
- **THEN** both tokens resolve to the same inventory key
- **AND** the remote PV is the lower `currentRelease` of the two documents
- **AND** the commands do not interpret a supplied version as a CLI version pin

#### Scenario: Not an image or wait-edge provider

- **WHEN** policy is resolved for `dev-util/kiro-ide-bin`
- **THEN** the package is not an overlay wait-edge provider and is not emerged by the materialize image

### Requirement: claude-code-bin policy entry

The canonical hardcoded policy map SHALL include `dev-util/claude-code-bin` with technique `GitMvAndManifest`, the `latest` and `stable` release channels specified by `update-source`, and the architectures `amd64` and `arm64`. The package SHALL NOT be an overlay wait-edge provider and SHALL NOT be emerged by the materialize image.

#### Scenario: Policy resolution

- **WHEN** policy is resolved for `dev-util/claude-code-bin`
- **THEN** the technique is `GitMvAndManifest` with channels `latest` then `stable`
- **AND** the architectures are `amd64` and `arm64`

#### Scenario: Target does not select a version

- **WHEN** `outdated` or `update` selects `dev-util/claude-code-bin`, or the unambiguous bare name `claude-code-bin`
- **THEN** both tokens resolve to the same inventory key
- **AND** the target versions come from the channel feeds, not from a supplied version

### Requirement: claude-desktop-bin policy entry

The canonical hardcoded policy map SHALL include `dev-util/claude-desktop-bin` with technique `GitMvAndManifest`, the apt package index source specified by `update-source`, no release channels, and the architectures `amd64` and `arm64`. The package SHALL NOT be an overlay wait-edge provider and SHALL NOT be emerged by the materialize image.

#### Scenario: Policy resolution

- **WHEN** policy is resolved for `dev-util/claude-desktop-bin`
- **THEN** the technique is `GitMvAndManifest` with an apt package index source
- **AND** the policy names no release channel and the architectures `amd64` and `arm64`

#### Scenario: Target does not select a version

- **WHEN** `outdated` or `update` selects `dev-util/claude-desktop-bin`, or the unambiguous bare name `claude-desktop-bin`
- **THEN** both tokens resolve to the same inventory key
- **AND** the remote PV comes from the package indexes, not from a supplied version

#### Scenario: Not an image or wait-edge provider

- **WHEN** policy is resolved for `dev-util/claude-desktop-bin`
- **THEN** the package is not an overlay wait-edge provider and is not emerged by the materialize image

### Requirement: Grok Bot GitMv rewrites the commit pin

Before `ebuild manifest` on a `dev-util/grok-bot-bin` `GitMvAndManifest` apply, the program SHALL fetch both stable download feeds again and SHALL replace the ebuild's `GROK_BOT_COMMIT` assignment with the `commitSha` of the feeds that report the planned PV. The rename to the remote PV SHALL still happen as specified for `GitMvAndManifest`. The rest of the ebuild body, including `IUSE`, `RDEPEND`, `SRC_URI` shape, and install layout, SHALL be preserved.

Apply SHALL hard-fail the package without overlay mutation when no feed reports the planned PV; the `commitSha` values of the feeds that do differ; one of their `debUrl` values is not `https://downloads.cursor.com/grokbot/stable/<commitSha>/linux/<x64|arm64>/grok-bot_<version>_<amd64|arm64>.deb` for that arch and version; or the ebuild has no such assignment.

#### Scenario: Commit moves with the version

- **WHEN** apply bumps `grok-bot-bin` from `0.61.0` to `0.62.0` and both feeds report version `0.62.0`, commit `abc123`, and `debUrl` values ending in `grok-bot_0.62.0_amd64.deb` and `grok-bot_0.62.0_arm64.deb` under that commit
- **THEN** the new ebuild is `grok-bot-bin-0.62.0.ebuild`
- **AND** its `GROK_BOT_COMMIT` assignment is `abc123`
- **AND** `IUSE` and the `/opt/grok-bot` install layout are unchanged

#### Scenario: Feed moved past the planned version

- **WHEN** the planned remote PV is `0.62.0` and both feeds fetched at apply time report `0.63.0`
- **THEN** that package hard-fails
- **AND** the overlay ebuild is not renamed

#### Scenario: One architecture is ahead

- **WHEN** the planned remote PV is `0.62.0`, the linux-x64 feed reports `0.63.0`, and the linux-arm64 feed reports `0.62.0` with commit `abc123`
- **THEN** the new ebuild is `grok-bot-bin-0.62.0.ebuild` with `GROK_BOT_COMMIT` `abc123`
- **AND** the package fails if a download for either architecture is missing under that commit

#### Scenario: Deb filename drifted

- **WHEN** a feed's `debUrl` does not end in `grok-bot_<version>_<arch>.deb` under that feed's `commitSha`
- **THEN** that package hard-fails
- **AND** `ebuild manifest` does not run for it
