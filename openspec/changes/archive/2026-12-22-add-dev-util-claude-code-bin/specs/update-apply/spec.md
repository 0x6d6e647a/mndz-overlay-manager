# Spec Delta

## ADDED Requirements

### Requirement: claude-code-bin policy entry

The canonical hardcoded policy map SHALL include `dev-util/claude-code-bin` with technique `GitMvAndManifest`, the `latest` and `stable` release channels specified by `update-source`, and an empty arch allowlist. The package SHALL NOT be an overlay wait-edge provider and SHALL NOT be emerged by the materialize image.

#### Scenario: Policy resolution

- **WHEN** policy is resolved for `dev-util/claude-code-bin`
- **THEN** the technique is `GitMvAndManifest` with channels `latest` then `stable`
- **AND** the arch allowlist is empty

#### Scenario: Target does not select a version

- **WHEN** `outdated` or `update` selects `dev-util/claude-code-bin`, or the unambiguous bare name `claude-code-bin`
- **THEN** both tokens resolve to the same inventory key
- **AND** the target versions come from the channel feeds, not from a supplied version

### Requirement: Claude Code channel units copy the ebuild body

A channel unit for `dev-util/claude-code-bin` SHALL write the new ebuild with the newest local ebuild's body unchanged. `SRC_URI` templates, `IUSE`, `REQUIRED_USE`, dependencies, the drop-in and the prefix wrapper SHALL be unchanged aside from `${PV}` expansion at build time.

#### Scenario: Bump keeps the CDN templates

- **WHEN** apply writes `claude-code-bin-2.1.355.ebuild` from `claude-code-bin-2.1.354.ebuild`
- **THEN** the two files have identical bodies

### Requirement: Anthropic key package policy entry

The canonical hardcoded policy map SHALL include `sec-keys/openpgp-keys-anthropic-claude-code` with technique `Unsupported` and a reason saying that Anthropic publishes the key at an unversioned URL and that a key change is a manual bump. `update` SHALL soft-skip the package with that reason and leave its ebuild in place.

#### Scenario: update soft-skips

- **WHEN** `update` selects `sec-keys/openpgp-keys-anthropic-claude-code`
- **THEN** the package is soft-skipped with the unsupported reason
- **AND** the ebuild filename stays `openpgp-keys-anthropic-claude-code-20260401.ebuild`

## MODIFIED Requirements

### Requirement: GitMvAndManifest apply steps

For a package with technique `GitMvAndManifest` that is outdated, the apply procedure SHALL: (1) select the newest local ebuild by PV ordering; (2) verify the package’s non-live ebuilds have complete matching md5-cache as specified by the `md5-cache` capability (hard-fail with `gencache` / `gencache --force` recovery text when not); (3) verify involved paths are clean in git; (4) rename that ebuild file so its version component equals the remote PV (without inventing a revision); (5) run Portage `ebuild` on the new ebuild file with the `manifest` command from the package directory as the working directory; (6) run package-scoped Portage `egencache` for `category/package` as specified by `md5-cache`; (7) pass the unit's smoke gate as specified by `update-smoke-gate`; (8) create a signed overlay git commit for that unit’s changed paths with message `category/package: version` where `version` is the remote PV string without a leading `v`, **immediately** after the gate passes except when the overlay ceiling-provider commit-after-ensure rule above applies; (9) push the overlay as specified by `overlay-push`. Success for that package SHALL mean the commit is present in the overlay worktree HEAD and pushed, not that paths are deferred for a later package-wide commit barrier covering unrelated packages.

When the ebuild filename changes, staged paths SHALL include at least: the **old** ebuild path (so the deletion is recorded), the **new** ebuild path, the package `Manifest`, and the affected `metadata/md5-cache/` paths for that package. Staging only the new ebuild and Manifest without the old path or without cache paths after a successful egencache is insufficient. Other ebuild versions in the same directory that were not selected as newest SHALL be left in place and SHALL NOT be staged by this update except as required for shared Manifest/cache package regeneration side effects already covered by package-scoped egencache path inclusion.

A `GitMvAndManifest` package whose policy names release channels SHALL instead be applied as specified by `release-channels`: one unit per channel line, each keeping steps (2) and (5) through (9), and a prune unit for leftover versions.

#### Scenario: Rename and manifest for new PV

- **WHEN** newest local ebuild is `deno-bin-2.9.2.ebuild` and remote PV is `2.9.3`
- **THEN** the ebuild is renamed to `deno-bin-2.9.3.ebuild` and `ebuild ./deno-bin-2.9.3.ebuild manifest` runs with cwd set to the package directory

#### Scenario: Commit stages old ebuild deletion with new ebuild Manifest and cache

- **WHEN** a successful update renames `grok-build-bin-0.2.99-r1.ebuild` to `grok-build-bin-0.2.101.ebuild`, regenerates Manifest, and regenerates md5-cache
- **THEN** the signed commit for that package stages the old ebuild path (deletion), the new ebuild path, `Manifest`, and affected md5-cache paths
- **AND** after the commit the old ebuild path is not left as an unstaged deletion in the work tree solely because it was omitted from `git add`

#### Scenario: Commit message format

- **WHEN** a successful update commit is created for `dev-lang/deno-bin` at version `2.9.2`
- **THEN** the commit message is exactly `dev-lang/deno-bin: 2.9.2`

#### Scenario: Local revision does not block newer PV

- **WHEN** local newest version is `0.2.99-r1` and remote PV is `0.2.101`
- **THEN** the package is treated as outdated and the new ebuild filename uses `0.2.101` without `-r1`

#### Scenario: GitMv success is committed immediately

- **WHEN** GitMv rename, `ebuild … manifest`, package egencache, and the smoke gate succeed for a package that is not delaying commit until ensure
- **THEN** the program creates the signed overlay commit for that package before treating the package as apply success
- **AND** it does not leave those paths pending a later package-wide commit barrier

#### Scenario: GitMv gate failure is not committed

- **WHEN** GitMv rename, `ebuild … manifest`, and package egencache succeed and the smoke gate fails
- **THEN** no overlay commit is created for that unit and the unit is held as specified by `held-units`

#### Scenario: Missing cache blocks GitMv before rename

- **WHEN** the package would be updated but md5-cache is missing for a non-live ebuild
- **THEN** the unit hard-fails without renaming the ebuild

#### Scenario: Channel package is not renamed newest-only

- **WHEN** `dev-util/claude-code-bin` holds `2.1.354` and `2.1.345`, and both channels have moved
- **THEN** `update` applies one `latest` unit and one `stable` unit as specified by `release-channels`
- **AND** each unit's commit message names its own target version

### Requirement: Dirty involved paths block package update

Before mutating an apply unit, the program SHALL check that the unit’s involved paths are clean relative to git HEAD (not modified or staged with uncommitted changes). For `GitMvAndManifest`, involved paths are the newest ebuild file and the package `Manifest`, except that a channel unit's involved paths are those `release-channels` names. For each `DepsAndAssets` planned PV unit, involved paths are the template or target ebuild path for that PV and the package `Manifest`. If any involved path is dirty, the unit SHALL hard-fail without mutating. Dirtiness of unrelated paths SHALL NOT fail the unit. After a prior unit in the same package has successfully committed, dirt from that unit SHALL NOT remain uncommitted and therefore SHALL NOT cause the next unit’s dirty check to fail solely due to that prior unit’s work.

#### Scenario: Dirty Manifest fails package

- **WHEN** the package `Manifest` has uncommitted modifications before a unit starts
- **THEN** the update unit hard-fails and the ebuild is not renamed or rewritten

#### Scenario: Unrelated dirty file does not fail package

- **WHEN** only a different package’s files are dirty
- **THEN** dirty checks for the current unit still pass

#### Scenario: Prior committed PV does not dirty-fail next PV

- **WHEN** a DepsAndAssets package materializes planned PV `0.82.0` successfully (including its signed overlay commit) and then materializes planned PV `0.84.0` on a tree with no foreign dirt
- **THEN** the dirty check for `0.84.0` passes even though `0.82.0` updated the shared `Manifest` earlier in the same `update` run

#### Scenario: Prior channel unit does not dirty-fail the next

- **WHEN** the `latest` unit of `dev-util/claude-code-bin` commits and the `stable` unit starts on a tree with no foreign dirt
- **THEN** the `stable` unit's dirty check passes
