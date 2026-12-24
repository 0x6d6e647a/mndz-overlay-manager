# rebuild-command Specification

## Purpose

Define the `rebuild` command, which republishes the overlay's current versions of named packages as new ebuild revisions with newly built assets.

## Requirements

### Requirement: Rebuild requires named packages

The program SHALL provide `rebuild PACKAGE...`, which takes one or more package targets, resolved as for `update`. No target, an unknown target or an ambiguous target SHALL be an error with exit status `1` or the usage error status, before any package work. A version SHALL NOT be accepted as an argument, and `--exclude` SHALL be rejected.

#### Scenario: No package

- **WHEN** the operator runs `rebuild` without a package
- **THEN** the command fails with a usage error and changes nothing

#### Scenario: Bare name

- **WHEN** the operator runs `rebuild opencode` and only `dev-util/opencode` has that name
- **THEN** `dev-util/opencode` is selected

### Requirement: Rebuild accepts only DepsAndAssets packages

If any selected package does not use the `DepsAndAssets` technique, or has no non-live ebuild, `rebuild` SHALL exit with status `1` before any package work and SHALL name each such package and the reason.

#### Scenario: Package without assets

- **WHEN** the operator runs `rebuild opencode bun-bin`
- **THEN** the command exits with status `1`, names `dev-lang/bun-bin`, and does not rebuild `opencode`

### Requirement: Rebuild selects versions by moved tags

For each package, `rebuild` SHALL compare recorded commits with live upstream tags, ignoring the check cache. If any version's tag has moved or is gone, it SHALL select only those versions. Otherwise it SHALL select every non-live version in the overlay. It SHALL NOT add a newer upstream version or remove another version.

#### Scenario: One of two versions moved

- **WHEN** the overlay has `crush` 1.0.0 and 1.1.0, and only the tag of 1.1.0 has moved
- **THEN** only 1.1.0 is rebuilt

#### Scenario: Nothing moved

- **WHEN** `rebuild ralph-tui` runs and its tag has not moved
- **THEN** the current version of `ralph-tui` is rebuilt

#### Scenario: Newer version upstream

- **WHEN** a newer released version exists upstream
- **THEN** `rebuild` does not apply it

### Requirement: A moved tag needs a full release to be rebuilt

`rebuild` SHALL fail a version whose tag has moved unless the tag has a published GitHub release that is neither a draft nor a prerelease. It SHALL fail a version whose tag no longer exists. In both cases nothing SHALL be published for that version, and the message SHALL say why.

#### Scenario: New tag not released yet

- **WHEN** `v2.6.7` was recreated on another commit and has no release yet
- **THEN** `rebuild opencode` fails and says that the tag has no full GitHub release

#### Scenario: Tag deleted

- **WHEN** the version's tag does not exist upstream
- **THEN** `rebuild` fails and says that the tag no longer exists

### Requirement: Running rebuild approves the new source

`rebuild` SHALL NOT ask for confirmation of a moved tag. Before building, it SHALL log a message, visible at the default log level, with the recorded commit, the new commit and a GitHub URL comparing them.

#### Scenario: Moved tag

- **WHEN** `rebuild opencode` rebuilds 2.6.7 after its tag moved from `adc7011…` to `e78283a…`
- **THEN** the operator sees both commits and a `https://github.com/anomalyco/opencode/compare/…` URL
- **AND** the command continues without a prompt

### Requirement: Rebuild always builds new assets under a new revision

`rebuild` SHALL write each version as the next ebuild revision after the highest local one, and SHALL build its assets from the current upstream source without reusing a published release. The assets revision SHALL equal the new ebuild revision. Existing releases SHALL be left as they are.

#### Scenario: First revision

- **WHEN** `opencode-2.6.7` is rebuilt
- **THEN** the overlay has `opencode-2.6.7-r1.ebuild` and not `opencode-2.6.7.ebuild`
- **AND** the assets release is `opencode-2.6.7-r1`, and release `opencode-2.6.7` still exists

#### Scenario: Dependencies unchanged

- **WHEN** the lock file is the same at the old and new commit
- **THEN** the assets are still built and published again

#### Scenario: Release name already taken

- **WHEN** a release `opencode-2.6.7-r1` already exists
- **THEN** the version fails before the overlay or the assets repository changes, and the message names that release

### Requirement: Rebuild replaces the source archive record

`rebuild` SHALL download the version's upstream source files again and record their new sizes and hashes in the Manifest. Records of other versions SHALL still be enforced.

#### Scenario: Archive changed upstream

- **WHEN** the Manifest records 123917298 bytes for `opencode-2.6.7.tar.gz` and upstream now serves 125133827 bytes
- **THEN** the rebuilt version's Manifest records the new size and hashes

### Requirement: Rebuilt versions keep a valid lane

`rebuild` SHALL derive `KEYWORDS` and the runtime requirement from the current source and the runtime ceilings, considering only versions already in the overlay. If the new source fits no lane, the version SHALL fail before anything is built.

#### Scenario: New source needs a newer runtime

- **WHEN** the moved tag's source needs a runtime above every lane's ceiling
- **THEN** the version fails, and the message names the requirement

### Requirement: Rebuild publishes as update does

Unless this capability says otherwise, every requirement on how `update` authenticates, checks free space, schedules, builds, gates, signs, pushes, holds failed units, stops and exits SHALL apply to `rebuild`. `rebuild` SHALL accept `--no-compile-cache` and the count options with the same meaning as for `update`.

#### Scenario: Smoke gate fails

- **WHEN** the rebuilt version fails its smoke gate
- **THEN** nothing is published, the unit is held as for `update`, and the command exits as `update` would

#### Scenario: Gate passes

- **WHEN** the rebuilt version passes every gate run
- **THEN** the assets release is published first and the signed overlay commit is pushed after it
