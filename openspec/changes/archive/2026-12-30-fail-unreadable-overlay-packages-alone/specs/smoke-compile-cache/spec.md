# Spec Delta

## ADDED Requirements

### Requirement: Unreadable packages keep their compile cache

A package whose overlay directory is unreadable, as `ebuild-discovery` defines it, SHALL count as a package of the overlay when `smoke` or `update` cleans the compile cache. Its cache SHALL NOT be removed as outside inventory.

#### Scenario: Package directory cannot be listed

- **WHEN** the directory of `dev-util/codex` cannot be listed, its compile cache was used yesterday, and `update` gates another package
- **THEN** the cache of `dev-util/codex` is still there after the cleanup
