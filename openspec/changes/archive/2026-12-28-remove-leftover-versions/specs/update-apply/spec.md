# Spec Delta

## RENAMED Requirements

- FROM: `### Requirement: GitMvAndManifest leaves other versions`
- TO: `### Requirement: A GitMvAndManifest version unit leaves other versions`

## MODIFIED Requirements

### Requirement: A GitMvAndManifest version unit leaves other versions

The unit that moves a `GitMvAndManifest` package to a new version SHALL leave the package's other versions in place. `leftover-versions` specifies when `update` removes them, and `release-channels` does so for a package with release channels. The rename of the newest ebuild SHALL honor the rename-away guard of `overlay-atom-closure`, except that a `dev-lang/bun-bin` compile pin SHALL be kept by adding the latest version and rewriting the pin's SLOT as specified for bun-bin.

#### Scenario: Binary update does not delete siblings

- **WHEN** a `GitMvAndManifest` package directory has two ebuild versions and newest is renamed to a new remote PV
- **THEN** the non-selected older ebuild is left in place by that unit

#### Scenario: Rename-away of a required exact pin fails

- **WHEN** GitMv would rename the only matching provider PV away from an exact pin still required by a remaining consumer ebuild, and the provider is not bun-bin compile-pin keep
- **THEN** the GitMv unit hard-fails without renaming

#### Scenario: bun-bin compile pin does not hard-fail rename-away

- **WHEN** bun-bin GitMv would move newest `1.3.14` to `1.4.2` and a remaining opencode ebuild contains `=dev-lang/bun-bin-1.3.14` or `~dev-lang/bun-bin-1.3.14`
- **THEN** the unit does not hard-fail solely for that pin
- **AND** apply adds latest and keeps `1.3.14` as specified for bun-bin GitMv add-latest
