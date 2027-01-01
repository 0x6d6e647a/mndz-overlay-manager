# Spec Delta

## RENAMED Requirements

- FROM: `### Requirement: Cache schema version one stores latest or plan payloads`
- TO: `### Requirement: Cache file stores latest or plan payloads`

## MODIFIED Requirements

### Requirement: Cache file stores latest or plan payloads

A check-cache file SHALL include a schema version field and a map of package keys to entries. Each successful entry SHALL record a checked-at timestamp, a fingerprint, and either a latest-remote payload (remote PV for non-`DepsAndAssets` techniques without release channels), a channels payload (one remote PV per release channel, by label, for a `GitMvAndManifest` package whose policy names channels), or a deps payload (full runtime-lane plan sufficient for apply without re-listing or re-probing upstream). The program SHALL NOT require a separate config key for the cache file path.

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

## ADDED Requirements

### Requirement: Cache file with another schema version is not used

When the schema version of a check-cache file is not the one that the program writes, the program SHALL treat the file as empty and SHALL log one warning that names the file and the version it found. The next result that the program stores SHALL replace the file with one in its own schema version.

#### Scenario: File from an earlier build

- **WHEN** `outdated` runs, and an earlier build with a lower schema version wrote the cache file less than one TTL ago
- **THEN** the run logs the warning and checks every selected package live
- **AND** a second `outdated` within the TTL uses the new results and logs no such warning

#### Scenario: File from a later build

- **WHEN** a later build with a higher schema version wrote the cache file
- **THEN** the program ignores it in the same way, with the same warning
