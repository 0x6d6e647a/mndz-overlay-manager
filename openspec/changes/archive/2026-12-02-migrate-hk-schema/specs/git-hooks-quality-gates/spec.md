# Spec Delta

## ADDED Requirements

### Requirement: HK version and offline schema loading

The project quality gate SHALL support system-managed HK 2.15.0 or newer. The hook configuration SHALL load its schema without requiring a network download. `CONTRIBUTING.md` SHALL document the minimum supported HK version.

#### Scenario: Configuration loads on a fresh installation

- **WHEN** a contributor runs `hk validate` with HK 2.15.0, an empty HK cache, and no network access
- **THEN** HK loads and validates the repository hook configuration
