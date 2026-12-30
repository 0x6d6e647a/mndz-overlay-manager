# upstream-tag-guard Specification

## Purpose

Define which upstream git tags the manager trusts for new versions, how the published source commit is recorded in an ebuild, and how skipped versions and moved tags are reported.

## Requirements

### Requirement: New versions need a full GitHub release

For a `DepsAndAssets` package with a GitHub source, `outdated` and `update` SHALL skip an upstream version newer than every local one unless its tag has a published GitHub release that is neither a draft nor a prerelease. The next older version SHALL then be considered. A version already in the overlay SHALL NOT need a release.

#### Scenario: Tag without a release

- **WHEN** the overlay has `opencode` 2.5.1 and upstream has released 2.6.6 but only tagged `v2.6.7`
- **THEN** planning selects 2.6.6 if the lane's runtime allows it, and not 2.6.7

#### Scenario: Prerelease

- **WHEN** the newest tag `v2.7.0` has a release marked as a prerelease
- **THEN** 2.7.0 is skipped

#### Scenario: Local version without a release

- **WHEN** the overlay has 2.6.7 and upstream has no release for `v2.6.7`
- **THEN** 2.6.7 stays a candidate and is not removed for that reason

#### Scenario: Source from crates.io

- **WHEN** `sccache` 0.23.0 is tagged on GitHub without a release, and its ebuild downloads the source from crates.io
- **THEN** 0.23.0 is skipped

#### Scenario: npm source

- **WHEN** a `DepsAndAssets` package has an npm source
- **THEN** no GitHub release is looked up for its versions

### Requirement: Release lookup is limited to versions planning tries

The program SHALL look up releases newest version first, and only for versions that planning reaches before every lane has a target. A "not found" answer SHALL mean the version has no release. Any other lookup failure SHALL fail planning for that package and SHALL NOT count as a missing release.

#### Scenario: Package is up to date

- **WHEN** no upstream tag is newer than the newest local version
- **THEN** no release lookup is made for that package

#### Scenario: Newest version fills every lane

- **WHEN** three newer versions exist and the newest has a release and fills every lane
- **THEN** one release lookup is made for that package

#### Scenario: GitHub returns a server error

- **WHEN** the release lookup for a newer version returns HTTP 500
- **THEN** planning fails for that package with that error, and the version is not reported as having no release

### Requirement: Skipped versions are reported by age

For each version skipped for lack of a full release, `outdated` and `update` SHALL log one message naming the package, version and tag, and saying that it has no full GitHub release. The message SHALL be informational while the tag's commit is at most 24 hours old, or when it is older than the commit of the newest local version. Otherwise, and when a needed commit date cannot be read, it SHALL be a warning. The exit status SHALL NOT change.

#### Scenario: Release still being built

- **WHEN** `v2.6.7` was committed two hours ago and has no release
- **THEN** the message is logged at info level and is not shown at the default log level

#### Scenario: Tag was never released

- **WHEN** a newer tag's commit is three days old and it has no release
- **THEN** a warning names the package, version and tag

#### Scenario: Old tag that looks newer

- **WHEN** the overlay has `badger` 4.9.6, and tag `v20.07.0` from 2020 has no full release
- **THEN** the message is logged at info level, because the tag's commit is older than that of 4.9.6

### Requirement: Ebuilds record the upstream commit

When `update` or `rebuild` writes an ebuild whose `SRC_URI` downloads a GitHub tag archive, the ebuild SHALL contain exactly one line `# Upstream commit: <40-hex commit>` naming the commit of that archive. A missing line SHALL NOT by itself make a version need work.

#### Scenario: Version bump

- **WHEN** `update` writes `crush-1.2.0.ebuild` from the 1.1.0 ebuild
- **THEN** its commit line names the commit of tag `v1.2.0`, and the 1.1.0 commit is gone

#### Scenario: No tag archive

- **WHEN** `update` writes an ebuild whose source comes from crates.io
- **THEN** no commit line is added

#### Scenario: Older ebuild without the line

- **WHEN** an otherwise adequate ebuild has no commit line
- **THEN** `outdated` does not report it as needing work

### Requirement: The downloaded archive matches the planned commit

Before an ebuild with a commit line is gated or published, the program SHALL check that the archive recorded in the Manifest was made from the planned commit. If not, the version SHALL fail before its smoke gate, and the message SHALL name both commits. A cached archive from another commit SHALL be discarded and downloaded again before the Manifest is regenerated.

#### Scenario: Tag moves during a run

- **WHEN** a tag moves after planning and before the archive is downloaded
- **THEN** that version fails before its smoke gate, and nothing is published for it

#### Scenario: Stale archive in the cache

- **WHEN** the manager distfiles hold `foo-1.2.0.tar.gz` from an earlier commit of the tag
- **THEN** that file is replaced by a fresh download before its hashes are recorded

#### Scenario: Archive without a commit

- **WHEN** the downloaded archive does not state its commit
- **THEN** that version fails, and the message says the archive's commit could not be read

### Requirement: Moved tags are reported

`outdated` and `update` SHALL compare each selected package's recorded commits with its upstream tags. For a tag that points to another commit, or no longer exists, they SHALL log one warning naming the package, version, tag, recorded commit and current commit if any, and the command `rebuild <category/package>`. The exit status SHALL NOT change. An ebuild without a commit line SHALL NOT be checked.

#### Scenario: Tag moved

- **WHEN** `opencode-2.6.7` records commit `adc7011…` and tag `v2.6.7` is now at `e78283a…`
- **THEN** a warning names both commits and `rebuild dev-util/opencode`
- **AND** `outdated` exits with status `0` if nothing else failed

#### Scenario: Tag deleted

- **WHEN** the recorded version's tag is not among the upstream tags
- **THEN** the warning says that the tag no longer exists

#### Scenario: Tag list unavailable

- **WHEN** listing the package's tags fails
- **THEN** no moved-tag warning is logged for that package

#### Scenario: Newer version available

- **WHEN** a package has a moved tag and a newer released version
- **THEN** `update` logs the warning and applies the newer version

### Requirement: Update does not revise a version whose tag moved

When a local version needs a new revision for another reason and its tag has moved or is gone, `update` SHALL fail that version before changing the overlay or publishing anything. The message SHALL name `rebuild <category/package>`.

#### Scenario: Keyword fix on a moved tag

- **WHEN** `opencode-2.6.7` needs new `KEYWORDS` and its tag has moved
- **THEN** `update` fails that version, names `rebuild dev-util/opencode`, and writes no ebuild for it

### Requirement: The archive of a new revision is downloaded and compared

An archive that is not cached SHALL be downloaded for the commit check, also when the Manifest already records it. Except in `rebuild`, it SHALL be the recorded file: when its size or hash differs, the version SHALL fail before its smoke gate, and the message SHALL name the command `rebuild <category/package>`.

#### Scenario: New revision without a cached archive

- **WHEN** `update` publishes `foo-1.2.0-r1`, the Manifest records `foo-1.2.0.tar.gz`, and the manager distfiles are empty
- **THEN** the archive is downloaded and checked, and its Manifest record stays the same

#### Scenario: Other bytes from the same commit

- **WHEN** the archive downloaded for `foo-1.2.0-r1` was made from the planned commit but has another hash than the Manifest records
- **THEN** that version fails before its smoke gate, and the message names `rebuild`
