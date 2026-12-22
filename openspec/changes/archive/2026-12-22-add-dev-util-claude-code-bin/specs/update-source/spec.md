# Spec Delta

## ADDED Requirements

### Requirement: Claude Code bin channel feeds

`dev-util/claude-code-bin` SHALL map to two release channels, in order: `latest`, with Http source `https://downloads.claude.ai/claude-code-releases/latest`, and `stable`, with Http source `https://downloads.claude.ai/claude-code-releases/stable`. Neither has a fallback URL. Each response body, trimmed, is that channel's PV. No update source SHALL be inferred from the ebuild.

#### Scenario: Plain-text channel versions

- **WHEN** the `latest` feed returns `2.1.355` and the `stable` feed returns `2.1.352`
- **THEN** the channel targets are `2.1.355` for `latest` and `2.1.352` for `stable`

#### Scenario: One feed fails

- **WHEN** the `stable` feed returns HTTP 503 or an empty body
- **THEN** the package's check is a fetch error
- **AND** no channel line or apply unit is produced for the package from a partial result

### Requirement: Anthropic key package source is not fetched

`sec-keys/openpgp-keys-anthropic-claude-code` SHALL map to Http source `https://downloads.claude.ai/keys/claude-code.asc` with no fallback. Because its technique is `Unsupported`, neither `outdated` nor `update` SHALL fetch that source.

#### Scenario: No version request

- **WHEN** `outdated` or `update` selects `sec-keys/openpgp-keys-anthropic-claude-code`
- **THEN** no HTTP request is made to `https://downloads.claude.ai/keys/claude-code.asc`
