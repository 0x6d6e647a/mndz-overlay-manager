# Spec Delta

## ADDED Requirements

### Requirement: KEYWORDS follow Codex and Python

`KEYWORDS` SHALL be the tilde form of the architectures that `ebuild-architectures` leaves of those that `dev-lang/python` slot `3.13` keywords, with no `-*` token and no bare arch token.

#### Scenario: Codex exists only on amd64

- **WHEN** `dev-util/codex` names only `amd64`, and `external-codex` is off by default
- **THEN** `KEYWORDS` is `~amd64`

#### Scenario: Codex gains an architecture

- **WHEN** `dev-util/codex` gains `~arm64` and every other default dependency names `arm64`
- **THEN** the next run adds `~arm64`

## REMOVED Requirements

### Requirement: KEYWORDS follow the Python 3.13 arch set

**Reason**: The package needs `dev-util/codex` by default, which does not exist on most of these architectures.

**Migration**: "KEYWORDS follow Codex and Python" replaces it.
