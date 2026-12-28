# sec-keys-openpgp-keys-anthropic-claude-code-seed Specification

## Purpose

Seeded overlay package truth for `sec-keys/openpgp-keys-anthropic-claude-code`: Anthropic's Claude Code release-signing key, pinned by fingerprint, for `verify-sig` in `dev-util/claude-code-bin`. The key also signs Claude Desktop's apt repository, which the smoke check of `dev-util/claude-desktop-bin` verifies.

## Requirements

### Requirement: Key package identity

The overlay SHALL ship `sec-keys/openpgp-keys-anthropic-claude-code` as `openpgp-keys-anthropic-claude-code-20260401.ebuild`, inheriting Gentoo's `sec-keys` eclass, with `KEYWORDS="~amd64 ~arm64"` and `SLOT="0"`. Its PV SHALL be the date Anthropic last changed the published key file.

#### Scenario: Seed ebuild

- **WHEN** the package directory is inspected
- **THEN** it holds `openpgp-keys-anthropic-claude-code-20260401.ebuild`
- **AND** the ebuild inherits `sec-keys`

### Requirement: Fingerprint is pinned

`SEC_KEYS_VALIDPGPKEYS` SHALL hold exactly one entry, fingerprint `31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE`, with source `manual`. A downloaded key file that holds any other primary key, or lacks that one, SHALL fail the build.

#### Scenario: Swapped key

- **WHEN** the downloaded key file holds a primary key with a different fingerprint
- **THEN** the build fails and the package is not installed

### Requirement: Key comes from Anthropic

`SRC_URI` SHALL be `https://downloads.claude.ai/keys/claude-code.asc`, renamed to `anthropic-claude-code-${PV}.asc`. The ebuild SHALL NOT fetch the key from a keyserver.

#### Scenario: Distfile name carries the version

- **WHEN** the Manifest is inspected
- **THEN** it has one `DIST` line, for `anthropic-claude-code-20260401.asc`

### Requirement: Installed key path

The package SHALL install the key as `/usr/share/openpgp-keys/anthropic-claude-code.asc`.

#### Scenario: Path used by verify-sig

- **WHEN** the package is installed
- **THEN** `/usr/share/openpgp-keys/anthropic-claude-code.asc` exists and lists fingerprint `31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE`

### Requirement: Key package metadata

`metadata.xml` SHALL name the overlay maintainer and SHALL set `bugs-to` to `https://github.com/anthropics/claude-code/issues`.

#### Scenario: Metadata

- **WHEN** `metadata.xml` is inspected
- **THEN** `bugs-to` is `https://github.com/anthropics/claude-code/issues`
