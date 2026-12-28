# Spec Delta

## MODIFIED Requirements

### Requirement: Grok Bot GitMv rewrites the commit pin

Before `ebuild manifest` on a `dev-util/grok-bot-bin` `GitMvAndManifest` apply, the program SHALL fetch both stable download feeds again and SHALL replace the ebuild's `GROK_BOT_COMMIT` assignment with the feed `commitSha`. The rename to the remote PV SHALL still happen as specified for `GitMvAndManifest`. The rest of the ebuild body, including `IUSE`, `RDEPEND`, `SRC_URI` shape, and install layout, SHALL be preserved.

Apply SHALL hard-fail the package without overlay mutation when any of the following holds: either feed's `version` differs from the planned remote PV; the two feeds' `commitSha` values differ; either `debUrl` is not `https://downloads.cursor.com/grokbot/stable/<commitSha>/linux/<x64|arm64>/grok-bot_<version>_<amd64|arm64>.deb` for that arch and version; or the ebuild has no `GROK_BOT_COMMIT` assignment to replace.

#### Scenario: Commit moves with the version

- **WHEN** apply bumps `grok-bot-bin` from `0.61.0` to `0.62.0` and both feeds report version `0.62.0`, commit `abc123`, and `debUrl` values ending in `grok-bot_0.62.0_amd64.deb` and `grok-bot_0.62.0_arm64.deb` under that commit
- **THEN** the new ebuild is `grok-bot-bin-0.62.0.ebuild`
- **AND** its `GROK_BOT_COMMIT` assignment is `abc123`
- **AND** `IUSE` and the `/opt/grok-bot` install layout are unchanged

#### Scenario: Feed moved past the planned version

- **WHEN** the planned remote PV is `0.62.0` and a feed fetched at apply time reports `0.63.0`
- **THEN** that package hard-fails
- **AND** the overlay ebuild is not renamed

#### Scenario: Deb filename drifted

- **WHEN** a feed's `debUrl` does not end in `grok-bot_<version>_<arch>.deb` under that feed's `commitSha`
- **THEN** that package hard-fails
- **AND** `ebuild manifest` does not run for it
