## MODIFIED Requirements

### Requirement: Units are held instead of left dirty

A unit SHALL be held when it has changed overlay files and has not committed, and one of these happens: its gate fails, its post-gate assets publication fails, the verification of its published assets fails, the command is interrupted, publishing halted, it is in a dependency cycle, or its passed gate went stale again after its one re-gate. Holding means saving its work, then rolling its overlay changes back.

#### Scenario: Gate failure

- **WHEN** the gate for `dev-util/hk-2.13.0` fails
- **THEN** a held entry for that unit exists
- **AND** `dev-util/hk` in the overlay worktree matches `HEAD`

#### Scenario: Assets publication fails after the gate

- **WHEN** an assets push fails after the unit passed the gate
- **THEN** the unit hard-fails and an entry with reason `publish` captures its patch, staged distfiles, and gate logs before restoring the unit's overlay paths to `HEAD`
- **AND** no overlay commit is created for the unit

#### Scenario: Failure before the gate is not held

- **WHEN** `ebuild … manifest` fails for a unit after its rename
- **THEN** no held entry is written and the half-applied warning specified by `update-apply` is logged

#### Scenario: Stale gate after the re-gate

- **WHEN** a unit's re-gate passed and a resolved provider commits again before signing
- **THEN** a held entry with reason `stale-gate` exists for that unit
- **AND** the unit's overlay paths match `HEAD`
- **AND** no overlay commit is created for the unit

### Requirement: Held entry metadata

The metadata file SHALL be JSON with a schema version. For a PV unit it SHALL record:

- the package, PV, technique, and path (full or reuse);
- the lanes gated and each run's outcome;
- why it was held (`gate`, `publish`, `verify`, `interrupted`, `halted`, `cycle`, or `stale-gate`);
- the base `HEAD` commit;
- the planned release identities and their associated assets, and what is known about each asset's publication;
- the run id and time.

#### Scenario: Verify failure after publish

- **WHEN** a unit is held because its published asset failed verification
- **THEN** the metadata records reason `verify` and that the asset was published

#### Scenario: Gate failure before publish

- **WHEN** a unit is held because its gate failed
- **THEN** the metadata records reason `gate`, each run's `fail: <stage>` or skip outcome, and that nothing was published

#### Scenario: Stale gate after publishing

- **WHEN** a unit is held with reason `stale-gate` after its assets were published
- **THEN** the metadata records reason `stale-gate`, the outcomes of both gates, and that the assets were published

#### Scenario: Re-gate fails after publishing

- **WHEN** a unit's assets were published and its re-gate then fails a gated run
- **THEN** the unit is held with reason `gate`
- **AND** the metadata records that the assets were published
