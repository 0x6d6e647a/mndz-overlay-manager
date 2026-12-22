# Spec Delta

## ADDED Requirements

### Requirement: Channel entries fingerprint every channel feed

For a package whose policy names release channels, the stable identifier of the configured update source in the entry fingerprint SHALL cover every channel's label and source, in policy order. A change to a channel's label, source or order SHALL make the entry a miss.

#### Scenario: Channel source changes

- **WHEN** a stored entry for `dev-util/claude-code-bin` was written while the `stable` channel used a different URL
- **THEN** the entry is a miss and both channels are fetched again

## MODIFIED Requirements

### Requirement: Cache schema version one stores latest or plan payloads

A check-cache file SHALL include a schema version field equal to `1` and a map of package keys to entries. Each successful entry SHALL record a checked-at timestamp, a fingerprint, and either a latest-remote payload (remote PV for non-`DepsAndAssets` techniques without release channels), a channels payload (one remote PV per release channel, by label, for a `GitMvAndManifest` package whose policy names channels), or a deps payload (full runtime-lane plan sufficient for apply without re-listing or re-probing upstream). The program SHALL NOT require a separate config key for the cache file path.

#### Scenario: GitMv-style entry has remote PV

- **WHEN** a successful latest-only check for a package is stored
- **THEN** the entry includes a remote PV suitable for comparison and apply without another upstream latest fetch

#### Scenario: Deps entry has runtime-lane plan

- **WHEN** a successful `DepsAndAssets` plan for a package is stored
- **THEN** the entry includes a runtime-lane plan usable by apply without repeating upstream version listing and per-PV probes

#### Scenario: Channel entry has one PV per channel

- **WHEN** a successful check of `dev-util/claude-code-bin` is stored
- **THEN** the entry records the remote PV for `latest` and for `stable`
- **AND** an `update` within the TTL applies from those versions without fetching either feed again
