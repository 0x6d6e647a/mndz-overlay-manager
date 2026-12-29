# leftover-versions Specification

## Purpose

Define which ebuild versions of a package stay in the overlay, and how `outdated` and `update` list and remove the versions that nothing needs any more.

## Requirements

### Requirement: A version stays only if it is newest or needed

For a `GitMvAndManifest` package without release channels, the overlay SHALL keep the newest non-live version and every version that another overlay ebuild requires and no other kept version satisfies. Every other non-live version is a leftover. The newest version SHALL stay also when upstream's latest version is older. A live ebuild SHALL NOT be a leftover.

#### Scenario: Pinned version stays

- **WHEN** `dev-lang/bun-bin` has 1.3.14, 1.4.2, 1.4.4 and 1.5.0, and the only exact pin in the overlay is `~dev-lang/bun-bin-1.4.4`
- **THEN** 1.4.4 and 1.5.0 stay
- **AND** 1.3.14 and 1.4.2 are leftovers

#### Scenario: Minimum version keeps nothing old

- **WHEN** the only ebuild that names `dev-lang/bun-bin` requires `>=dev-lang/bun-bin-1.3.6:0`
- **THEN** every version except the newest is a leftover

#### Scenario: Older version added by hand

- **WHEN** `dev-lang/deno-bin` has 2.9.8 and 2.9.10, and no ebuild requires 2.9.8
- **THEN** 2.9.8 is a leftover

### Requirement: Update removes leftovers as its last step

After every selected package of the run has finished, `update` SHALL remove the leftovers of each selected package, judged by the ebuilds that are committed at that point. The removal of one package's leftovers SHALL be one prune unit under the rules of `update-apply`, `update-smoke-gate` and `held-units`. A leftover SHALL be reason enough for a run to do work. A package outside the selection SHALL keep its leftovers.

#### Scenario: Version freed in the same run

- **WHEN** `dev-lang/bun-bin` has 1.4.4 and 1.5.0, and the run moves the only `~dev-lang/bun-bin-1.4.4` pin to 1.5.0 and removes the ebuild that had the old pin
- **THEN** the same run smoke tests 1.5.0, removes 1.4.4 and pushes the commit `dev-lang/bun-bin: prune obsolete ebuilds`

#### Scenario: Leftovers are the only work

- **WHEN** no selected package has a newer version and `dev-lang/bun-bin` has two leftovers
- **THEN** `update` smoke tests the versions that stay and removes both leftovers in one commit

#### Scenario: Package with the pin fails

- **WHEN** `dev-util/opencode` fails its gate while moving its pin from 1.4.4 to 1.5.0
- **THEN** `dev-lang/bun-bin` 1.4.4 stays, because the committed ebuild still requires it

#### Scenario: Only the package with the pin is selected

- **WHEN** `update dev-util/opencode` moves the last pin away from `dev-lang/bun-bin` 1.4.4
- **THEN** that run leaves `dev-lang/bun-bin` unchanged
- **AND** a later run that selects `dev-lang/bun-bin` removes 1.4.4

### Requirement: Leftovers do not affect other packages

A leftover SHALL NOT make another package wait, change another package's plan, or make another package fail. A removal that fails or is held SHALL be reported for its own package and SHALL make `update` exit with status `1`. Every commit that the run made before it SHALL stay.

#### Scenario: Nothing waits for a removal

- **WHEN** `dev-lang/bun-bin` has a leftover and no newer version, and `dev-util/opencode` has a newer version
- **THEN** `dev-util/opencode` starts without waiting for `dev-lang/bun-bin`

#### Scenario: Removal fails its gate

- **WHEN** `dev-util/opencode` was published and the smoke test before the removal of a `dev-lang/bun-bin` leftover then fails
- **THEN** the leftover stays in the overlay and the removal is held
- **AND** the `dev-util/opencode` commits stay, and `update` exits with status `1` naming `dev-lang/bun-bin`

### Requirement: Removals that a run skips

`update` SHALL NOT remove leftovers of a package whose own check or update failed or was held in that run. It SHALL NOT start a removal once the run is stopping or publishing has halted. A skipped removal SHALL NOT be reported as a failure of its own, and a later run SHALL remove what is then still a leftover.

#### Scenario: The package's own update fails

- **WHEN** `dev-lang/bun-bin` has a leftover and its move to a newer version fails its gate
- **THEN** the leftover stays and only the failed update is reported

#### Scenario: Run is stopped before the last step

- **WHEN** the operator presses Ctrl-C while a package is still building
- **THEN** no removal starts
- **AND** the next run removes the leftovers

### Requirement: A running removal is shown

With indicators enabled, `update` SHALL show a running removal in the row of its package, with its current step and any wait. The row SHALL appear also when the package had no other work. The removal SHALL NOT change the number of finished packages or the package total in the header.

#### Scenario: Package had no other work

- **WHEN** seven packages have finished and the removal of a `dev-lang/bun-bin` leftover starts, with `dev-lang/bun-bin` not among them
- **THEN** a `dev-lang/bun-bin` row shows the removal's current step
- **AND** the header still shows seven of seven

### Requirement: Outdated lists leftovers

After a package's version line, if it has one, `outdated` SHALL print `category/package PV -> removed` for each leftover, in ascending PV order and without a revision. It SHALL judge by the ebuilds in the overlay, not by what other packages would change in the same run. When it cannot tell which versions are needed, it SHALL report an error for the package and print no removal line for it.

#### Scenario: Two leftovers and no newer version

- **WHEN** `dev-lang/bun-bin` is at upstream's latest version and has the leftovers 1.3.14 and 1.4.2-r1
- **THEN** stdout has `dev-lang/bun-bin 1.3.14 -> removed` followed by `dev-lang/bun-bin 1.4.2 -> removed`, and no other line for the package

#### Scenario: Newer version and a leftover

- **WHEN** `dev-lang/bun-bin` has 1.3.14 as a leftover, its newest version is 1.5.0 and upstream has 1.5.1
- **THEN** stdout has `dev-lang/bun-bin 1.5.0 -> 1.5.1` followed by `dev-lang/bun-bin 1.3.14 -> removed`

#### Scenario: Pinned version is not listed

- **WHEN** an overlay ebuild still requires `~dev-lang/bun-bin-1.4.4`
- **THEN** stdout has no `dev-lang/bun-bin 1.4.4 -> removed` line

#### Scenario: Local version is ahead of upstream

- **WHEN** a package's newest version is newer than upstream's latest and it has a leftover
- **THEN** the usual warning is logged and the leftover's line is printed

#### Scenario: An ebuild cannot be read

- **WHEN** a package has more than one version and an ebuild that may require one of them cannot be read
- **THEN** `outdated` reports an error for the package and prints no `-> removed` line for it

### Requirement: Update prints each version it removed

For each version that a prune unit removed, committed and pushed, `update` SHALL print `category/package PV -> removed` to standard output, after the package's version lines, in ascending PV order and without a revision. This SHALL hold for every package that `update` prunes. A version that the same unit replaced with a newer one SHALL NOT get such a line.

#### Scenario: DepsAndAssets package moves to a new version

- **WHEN** `update` publishes `dev-util/opencode` 2.7.0 and then prunes 2.6.7
- **THEN** stdout has the version lines for 2.7.0 followed by `dev-util/opencode 2.6.7 -> removed`

#### Scenario: Removal is the only work

- **WHEN** `update` only removes `dev-lang/bun-bin` 1.3.14 and 1.4.2
- **THEN** stdout has one `-> removed` line for each of the two

#### Scenario: Renamed ebuild

- **WHEN** `update` moves `dev-lang/deno-bin` from 2.9.10 to 2.9.11
- **THEN** stdout has only `dev-lang/deno-bin 2.9.10 -> 2.9.11` for that package

#### Scenario: Removal is held

- **WHEN** a prune unit fails its gate, or its push fails
- **THEN** stdout has no `-> removed` line for its versions
