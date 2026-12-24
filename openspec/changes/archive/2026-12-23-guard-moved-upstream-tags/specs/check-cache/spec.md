# Spec Delta

## ADDED Requirements

### Requirement: Deps entries keep upstream tag findings

A successful `DepsAndAssets` entry for a GitHub source SHALL store the versions skipped for lack of a full release with their commit dates, the commit date of the newest local version when a version was skipped, and the commits that planning saw for the tags of the local and planned versions. A run that uses the entry SHALL report skipped versions and moved tags from it as a live run would, judging age at the time of that run. An entry without these fields SHALL be a miss.

#### Scenario: Second run within the TTL

- **WHEN** `outdated` warns about a moved tag and runs again within the TTL
- **THEN** the second run logs the same warning without listing tags again

#### Scenario: Entry from an older build

- **WHEN** a deps entry for a GitHub source was written before these fields existed
- **THEN** the package is planned live once and the entry is rewritten

#### Scenario: Skipped version passes 24 hours

- **WHEN** a cached skipped version's commit was 23 hours and 59 minutes old when stored and is over 24 hours old now
- **THEN** the message is a warning
