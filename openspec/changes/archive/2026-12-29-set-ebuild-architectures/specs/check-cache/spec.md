# Spec Delta

## MODIFIED Requirements

### Requirement: Never cache fetch or plan failures

The program SHALL NOT write check-cache entries for packages whose check or plan ends in fetch failure or plan failure. An outcome whose version waits for an architecture SHALL NOT be written either. Every other successful outcome, including up-to-date (Ok), ahead-of-upstream, and outdated, SHALL be eligible to store when the cache is enabled.

#### Scenario: Fetch error not stored

- **WHEN** upstream fetch fails for a package during `outdated` or `update`
- **THEN** no successful cache entry for that failure outcome is written for reuse as a hit

#### Scenario: Waiting version not stored

- **WHEN** the feeds of `dev-util/grok-bot-bin` report different versions
- **THEN** the next run asks both feeds again, also within the TTL

#### Scenario: Ok packages stored

- **WHEN** a configured package is successfully determined to be up to date and the cache is enabled
- **THEN** an entry for that package may be stored so a later run can skip network for it within TTL
