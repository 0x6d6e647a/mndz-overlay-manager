# Spec Delta

## ADDED Requirements

### Requirement: Pruned lane state passes a smoke gate

After planned PV units succeed, a DepsAndAssets prune that removes ebuilds SHALL gate the retained non-live package state, including versions retained for overlay atom closure, as specified by `update-smoke-gate` before its separate commit.

#### Scenario: Exact-pin keep is gated

- **WHEN** a committed consumer's exact pin retains an older provider PV outside the planned lane set
- **THEN** that retained PV is included in the prune gate plan alongside the planned retained PVs
