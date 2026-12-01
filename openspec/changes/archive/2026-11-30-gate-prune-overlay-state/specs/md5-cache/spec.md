# Spec Delta

## ADDED Requirements

### Requirement: Prune cache is part of the gated candidate

A prune unit SHALL regenerate package md5-cache after deletion and Manifest preparation and before its smoke gate. Its candidate SHALL include the affected cache additions, updates, and deletions together with the prune paths.

#### Scenario: Obsolete cache entry

- **WHEN** prune deletes an obsolete ebuild and its cache entry
- **THEN** the smoke candidate and any resulting signed commit both omit that entry
