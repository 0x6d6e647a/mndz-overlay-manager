# release-channels Specification

## Purpose

Ordered upstream release channels for `GitMvAndManifest` packages: which on-disk version serves each channel, how `outdated` reports channel gaps, and how `update` writes, gates, commits and prunes one ebuild per channel.

## Requirements

### Requirement: Channel policies

A `GitMvAndManifest` policy MAY name an ordered list of two or more release channels. Each channel has a distinct label and its own update source; the first is the default channel. A policy that names no channels SHALL keep single-feed behavior: one unlabelled `outdated` line and a rename of the newest ebuild.

#### Scenario: Package without channels

- **WHEN** `dev-lang/deno-bin`, which names no channels, is outdated from `2.9.2` to `2.9.3`
- **THEN** `outdated` prints one unlabelled line and `update` renames the newest ebuild as before

#### Scenario: Channel order

- **WHEN** `dev-util/claude-code-bin` names `latest` then `stable`
- **THEN** `latest` is its default channel

### Requirement: Local versions serve channels by rank

Local non-live versions SHALL be ranked newest first, with all revisions of one PV counting as one version. The channel at position `i` in policy order SHALL be served by the local version at rank `i`, or by the oldest local version when there are fewer local versions than channels.

#### Scenario: Two versions, two channels

- **WHEN** the package holds `2.1.354` and `2.1.345`
- **THEN** `latest` is served by `2.1.354` and `stable` by `2.1.345`

#### Scenario: One version serves both

- **WHEN** the package holds only `2.1.355`
- **THEN** both `latest` and `stable` are served by `2.1.355`

### Requirement: Planned versions

Each channel's target SHALL be the version its feed reports. When a target is older than the version serving that channel, the channel SHALL be ahead, and its serving version SHALL stand in for its target. The planned set SHALL be the distinct resulting versions. A channel's target is present when a local ebuild has that PV at any revision.

#### Scenario: Channels coincide

- **WHEN** `latest` and `stable` both report `2.1.355`
- **THEN** the planned set is `{2.1.355}`

#### Scenario: Latest channel rolls back

- **WHEN** the package holds `2.1.356` and `2.1.352`, `latest` reports `2.1.355` and `stable` reports `2.1.352`
- **THEN** `latest` is ahead and the planned set is `{2.1.356, 2.1.352}`

### Requirement: Channel outdated lines

For each channel, in policy order, whose target is not present, that is not ahead, and whose target no earlier channel line already has, `outdated` SHALL print `category/package FROM -> TO (label)`, where `FROM` is the serving version and `TO` the target. An ahead channel SHALL get the ahead warning and no line.

#### Scenario: Both channels behind

- **WHEN** the package holds `2.1.354` and `2.1.345`, `latest` reports `2.1.355` and `stable` reports `2.1.352`
- **THEN** stdout has `dev-util/claude-code-bin 2.1.354 -> 2.1.355 (latest)` followed by `dev-util/claude-code-bin 2.1.345 -> 2.1.352 (stable)`

#### Scenario: Both channels move to one new version

- **WHEN** the package holds `2.1.355` and `2.1.352`, and both channels report `2.1.356`
- **THEN** stdout has `dev-util/claude-code-bin 2.1.355 -> 2.1.356 (latest)` followed by `dev-util/claude-code-bin 2.1.352 -> removed`

#### Scenario: Up to date

- **WHEN** every channel's target is present and no local version is outside the planned set
- **THEN** `outdated` prints nothing for the package

### Requirement: Channel removal lines

After the channel lines, `outdated` SHALL print `category/package PV -> removed` for each local version that is outside the planned set and is not the `FROM` of a channel line. A version that another on-disk overlay ebuild still requires SHALL be kept and not listed.

#### Scenario: Stable catches up

- **WHEN** the package holds `2.1.356` and `2.1.352`, and both channels report `2.1.356`
- **THEN** stdout has only `dev-util/claude-code-bin 2.1.352 -> removed`

### Requirement: One unit per channel line

Each channel line SHALL be one apply unit, in policy order. The unit SHALL write `<pn>-TO.ebuild` with the body of the newest local ebuild (by PV, then revision), then regenerate the Manifest and package cache, pass the smoke gate for `TO`, and create the signed commit `category/package: TO`. Its success line SHALL carry the channel label.

#### Scenario: Latest bump

- **WHEN** `update` applies `2.1.354 -> 2.1.355 (latest)`
- **THEN** `claude-code-bin-2.1.355.ebuild` gets the newest ebuild's body, the gate tests `2.1.355`, and the commit message is `dev-util/claude-code-bin: 2.1.355`

#### Scenario: A revision reaches every channel

- **WHEN** the package holds `2.1.355-r1` and `2.1.352`, `latest` reports `2.1.357` and `stable` reports `2.1.356`
- **THEN** both new ebuilds get the body of `claude-code-bin-2.1.355-r1.ebuild`

### Requirement: A channel unit retires its old version

A channel unit SHALL delete every ebuild of its `FROM` version, in the same commit, when `FROM` is outside the planned set and no later channel unit of the same apply starts from it. Otherwise `FROM` SHALL stay. Retiring is subject to overlay atom closure, like a GitMv rename.

#### Scenario: Ordinary bump renames

- **WHEN** `update` applies `2.1.354 -> 2.1.355 (latest)` and `2.1.354` is not planned
- **THEN** the commit deletes `claude-code-bin-2.1.354.ebuild` and adds `claude-code-bin-2.1.355.ebuild`

#### Scenario: Old latest becomes stable

- **WHEN** the package holds only `2.1.355`, `latest` reports `2.1.360` and `stable` reports `2.1.355`
- **THEN** the `latest` unit adds `claude-code-bin-2.1.360.ebuild` and keeps `claude-code-bin-2.1.355.ebuild`

#### Scenario: Both channels leave one version

- **WHEN** the package holds only `2.1.355`, `latest` reports `2.1.362` and `stable` reports `2.1.360`
- **THEN** the `latest` unit adds `2.1.362` and keeps `2.1.355`
- **AND** the `stable` unit adds `2.1.360` and deletes `2.1.355`

### Requirement: Leftover versions are pruned

After every channel unit of a package succeeds, local versions outside the planned set that no unit deleted SHALL be removed by one prune unit. That unit SHALL follow the prune rules of `update-apply`, `update-smoke-gate` and `held-units`: gate the retained versions and commit separately. No prune SHALL run when a channel unit failed or was held.

#### Scenario: Prune after catch-up

- **WHEN** both channels report `2.1.356` and the package holds `2.1.356` and `2.1.352`
- **THEN** a prune unit deletes `2.1.352`, gates `2.1.356`, and creates its own signed commit

#### Scenario: Failed channel unit

- **WHEN** the `latest` unit fails its gate
- **THEN** no prune unit runs for the package in that `update`

### Requirement: Channel unit involved paths

A channel unit's involved paths for the dirty check SHALL be the newest local ebuild it copies, the target ebuild path, every `FROM` ebuild it would delete, and the package `Manifest`. Any of them being dirty SHALL hard-fail the unit without mutating.

#### Scenario: Dirty template

- **WHEN** the newest local ebuild has uncommitted edits before a channel unit starts
- **THEN** the unit hard-fails and writes no ebuild
