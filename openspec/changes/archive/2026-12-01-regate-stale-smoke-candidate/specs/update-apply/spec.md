## MODIFIED Requirements

### Requirement: Candidate rejection preserves unrelated overlay work

If closure validation rejects a prepared unit, the program SHALL restore only that unit's uncommitted changes when safe. If safe restoration cannot be established, it SHALL preserve the prepared changes and identify the affected paths. The outcome SHALL name the reason and report any assets already published by the unit. A stale smoke gate does not reject the unit: it follows the re-gate and `stale-gate` hold rules of `update-smoke-gate` and `held-units`.

#### Scenario: A rejected prune leaves earlier commits and unrelated edits intact

- **WHEN** a prepared prune is rejected because a newly committed consumer requires a version the prune would remove
- **THEN** the program restores the prune's ebuild, Manifest, and cache changes when safe
- **AND** the consumer commit, earlier provider commits, and unrelated staged and unstaged edits remain intact

#### Scenario: A concurrent edit prevents safe restoration

- **WHEN** a rejected unit's prepared paths can no longer be safely restored without overwriting other work
- **THEN** the program leaves the affected changes in place and reports the paths

#### Scenario: A stale gate is discovered after asset publication

- **WHEN** assets were published for a gated unit whose gate then goes stale before signing
- **THEN** the program gates the unit again against its published release
- **AND** if that re-gate also goes stale, the unit is held with reason `stale-gate` and the report names the already-published assets

#### Scenario: A stale gate is not a candidate rejection

- **WHEN** a unit's passed gate is stale and its latest candidate passes closure validation
- **THEN** the unit is re-gated or held, and the overlay paths are restored only by the hold's rollback
