# Spec Delta

## RENAMED Requirements

- FROM: `### Requirement: KEYWORDS amd64 only`
- TO: `### Requirement: KEYWORDS amd64 and arm64`

## ADDED Requirements

### Requirement: arm64 has no bundled Claude CLI

The offline deps asset has the bundled Claude CLI only for amd64. On `arm64` the ebuild SHALL refuse `bundled-claude` through a hand-written `arm64? ( !bundled-claude )` in `REQUIRED_USE`. With `bundled-claude` off, the installed image SHALL contain no `@anthropic-ai/claude-agent-sdk-linux-*` package on either architecture.

#### Scenario: Flag on arm64

- **WHEN** the package is emerged on `arm64` with `bundled-claude` enabled
- **THEN** Portage rejects the USE combination

#### Scenario: Default install on arm64

- **WHEN** the package is installed on `arm64` with default flags and without network access
- **THEN** `claude-agent-acp --version` prints the version
- **AND** no nested Claude CLI is installed

## MODIFIED Requirements

### Requirement: KEYWORDS amd64 and arm64

The ebuild SHALL set `KEYWORDS="-* ~amd64 ~arm64"`. It SHALL NOT keyword `arm`, `loong`, `ppc64`, `riscv`, `x86`, or `x64-macos`.

#### Scenario: Keyword set

- **WHEN** the ebuild is inspected
- **THEN** `KEYWORDS` is `-* ~amd64 ~arm64`

### Requirement: bundled-claude revision of the live PV

The live ebuild for installed PV `0.86.0` SHALL be `claude-agent-acp-0.86.0-r1.ebuild`. The unrevised `claude-agent-acp-0.86.0.ebuild` SHALL NOT remain the live file. `IUSE` SHALL include `bundled-claude` and `external-claude`, each off by default. `REQUIRED_USE` SHALL have `?? ( bundled-claude external-claude )`. `metadata.xml` SHALL describe `bundled-claude` as installing the Claude CLI bundled in the npm package, and SHALL describe `external-claude` as using a Claude Code executable supplied outside Portage via `CLAUDE_CODE_EXECUTABLE`.

#### Scenario: Revision path

- **WHEN** the external harness flag is published
- **THEN** the live ebuild path is `dev-util/claude-agent-acp/claude-agent-acp-0.86.0-r1.ebuild`
- **AND** `claude-agent-acp-0.86.0.ebuild` is not a live ebuild

#### Scenario: Flag defaults off

- **WHEN** the ebuild `IUSE` is inspected
- **THEN** `bundled-claude` is present and is not prefixed with `+`
- **AND** `external-claude` is present and is not prefixed with `+`

#### Scenario: At most one harness flag

- **WHEN** the ebuild `REQUIRED_USE` is inspected
- **THEN** it contains `?? ( bundled-claude external-claude )`

#### Scenario: Both harness flags are rejected

- **WHEN** the package is emerged with `bundled-claude` and `external-claude` both enabled
- **THEN** Portage rejects the USE combination
