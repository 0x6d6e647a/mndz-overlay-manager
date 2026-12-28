# Spec Delta

## ADDED Requirements

### Requirement: Apt entries fingerprint the package and every index

For a package with an apt package index source, the stable identifier of the configured update source in the entry fingerprint SHALL cover the Debian package name and every index URL, in policy order. A change to any of them SHALL make the entry a miss. A successful entry SHALL store the one fetched version, as for other latest-only sources.

#### Scenario: Index URL changes

- **WHEN** a stored entry for `dev-util/claude-desktop-bin` was written while the arm64 index had a different URL
- **THEN** the entry is a miss and both indexes are fetched again

#### Scenario: Update within the TTL

- **WHEN** `update` runs within the TTL after `outdated` reported `dev-util/claude-desktop-bin`
- **THEN** it applies from the stored version without fetching either index again
