# Spec Delta

## ADDED Requirements

### Requirement: Deps entries keep unreadable versions

A successful `DepsAndAssets` entry SHALL store the versions that planning skipped as unreadable, as specified by `runtime-lanes`, each with its reason. A run that uses the entry SHALL report them as a live run would. An entry without this field SHALL be a miss, for every ecosystem and source.

#### Scenario: Second run within the TTL

- **WHEN** `outdated` warns about a skipped unreadable version and runs again within the TTL
- **THEN** the second run logs the same warning without reading that version again

#### Scenario: Entry from an older build

- **WHEN** a deps entry was written before this field existed
- **THEN** the package is planned live once and the entry is rewritten

#### Scenario: Nothing was skipped

- **WHEN** planning skips no unreadable version
- **THEN** the entry records that and is usable, and no warning is logged
