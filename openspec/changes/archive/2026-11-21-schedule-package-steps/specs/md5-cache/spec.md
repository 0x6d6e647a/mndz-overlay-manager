## ADDED Requirements

### Requirement: Cache generator jobs

Standalone gencache and package-scoped update cache regeneration SHALL forward resolved `--jobs` to egencache. Standalone gencache processes its selected packages sequentially.

#### Scenario: Explicit generator count

- **WHEN** `--jobs 4 gencache` selects several packages
- **THEN** each generator invocation gets `--jobs 4`
