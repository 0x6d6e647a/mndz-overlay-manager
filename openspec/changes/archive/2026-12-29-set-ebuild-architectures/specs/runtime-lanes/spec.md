# Spec Delta

## ADDED Requirements

### Requirement: Lanes only where the package can be installed

A lane SHALL NOT target a package version when `ebuild-architectures` drops the lane's architecture for that version. The planner SHALL apply this before it collapses lane targets to unique versions. A version that no lane targets any more SHALL NOT be planned.

#### Scenario: Version planned only for a dropped architecture

- **WHEN** the `amd64` lanes target 0.84.0, the `s390` lanes target 0.82.0, and `ebuild-architectures` drops `s390`
- **THEN** the plan has only 0.84.0, and its `KEYWORDS` do not include `~s390`

#### Scenario: Dropped architecture has no lane line

- **WHEN** `ebuild-architectures` drops `s390` and the package has a newer version
- **THEN** `outdated` prints no line for a lane of `s390`

### Requirement: claude-agent-acp nodejs lanes are amd64 and arm64

Policy for `dev-util/claude-agent-acp` SHALL allowlist `amd64` and `arm64`. When that package is planned, the planner SHALL create nodejs lanes only for these two. When both have a target, planned `KEYWORDS` SHALL be `-* ~amd64 ~arm64`. Arches outside the allowlist SHALL NOT receive lane targets and SHALL NOT appear in planned `KEYWORDS`.

#### Scenario: riscv nodejs is excluded

- **WHEN** `dev-util/claude-agent-acp` is planned and gentoo `net-libs/nodejs` also keywords `riscv`
- **THEN** it has targets for `amd64` and `arm64`, and none for `riscv`

## REMOVED Requirements

### Requirement: claude-agent-acp nodejs lanes are amd64 only

**Reason**: The adapter also works on arm64.

**Migration**: "claude-agent-acp nodejs lanes are amd64 and arm64" replaces it.
