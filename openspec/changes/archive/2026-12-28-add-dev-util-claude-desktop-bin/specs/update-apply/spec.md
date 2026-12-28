# Spec Delta

## ADDED Requirements

### Requirement: claude-desktop-bin policy entry

The canonical hardcoded policy map SHALL include `dev-util/claude-desktop-bin` with technique `GitMvAndManifest`, the apt package index source specified by `update-source`, no release channels, and an empty arch allowlist. The package SHALL NOT be an overlay wait-edge provider and SHALL NOT be emerged by the materialize image.

#### Scenario: Policy resolution

- **WHEN** policy is resolved for `dev-util/claude-desktop-bin`
- **THEN** the technique is `GitMvAndManifest` with an apt package index source
- **AND** the policy names no release channel and the arch allowlist is empty

#### Scenario: Target does not select a version

- **WHEN** `outdated` or `update` selects `dev-util/claude-desktop-bin`, or the unambiguous bare name `claude-desktop-bin`
- **THEN** both tokens resolve to the same inventory key
- **AND** the remote PV comes from the package indexes, not from a supplied version

#### Scenario: Not an image or wait-edge provider

- **WHEN** policy is resolved for `dev-util/claude-desktop-bin`
- **THEN** the package is not an overlay wait-edge provider and is not emerged by the materialize image

### Requirement: Claude Desktop GitMv preserves the ebuild body

A `GitMvAndManifest` apply for `dev-util/claude-desktop-bin` SHALL rename the newest ebuild to the remote PV and SHALL NOT rewrite the ebuild body. The download templates, `IUSE`, dependencies and install layout SHALL be unchanged aside from `${PV}` expansion at build time.

#### Scenario: Bump keeps the download templates

- **WHEN** apply bumps `claude-desktop-bin` from `20.3155.1` to `20.3155.2`
- **THEN** the new ebuild is `claude-desktop-bin-20.3155.2.ebuild` with the body of the old one
- **AND** `claude-desktop-bin-20.3155.1.ebuild` is not left as a second live ebuild
- **AND** the Manifest has a `DIST` line for each architecture's `claude-desktop_20.3155.2` download
