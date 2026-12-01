# Spec Delta

## ADDED Requirements

### Requirement: Prune is a separately gated apply unit

When pruning removes ebuilds, `update` SHALL prepare Manifest and package cache, gate the prune candidate, then create and push a separate signed commit. The gate SHALL NOT hold the overlay critical section. Earlier successful PV commits SHALL remain intact if prune fails, is held, or is deferred. Prune SHALL NOT publish assets.

#### Scenario: Prune-only success

- **WHEN** prune is the only work and its gate passes
- **THEN** one signed prune commit containing the verified deletions and metadata is created and pushed

#### Scenario: Prune failure follows a PV commit

- **WHEN** a PV unit commits and the subsequent prune gate fails
- **THEN** the prune is held without creating its commit and the earlier PV commit remains intact

### Requirement: Prune preparation interruption is recoverable

The prune unit SHALL register recovery before deletion. Interruptions and publishing halts after mutation SHALL follow `held-units`; ordinary Manifest or cache preparation failures SHALL follow the existing half-applied failure policy. Candidate rejection SHALL follow the existing safe-restoration policy.

#### Scenario: Publishing halts during prune

- **WHEN** publishing halts after prune has changed paths but before its commit
- **THEN** prune is held and safely restored after capture, leaving earlier commits intact
