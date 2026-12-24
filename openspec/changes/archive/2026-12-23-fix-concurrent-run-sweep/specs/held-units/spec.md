# Spec Delta

## ADDED Requirements

### Requirement: Container failures have their own hold reason

A unit SHALL be held with reason `container` when its gate failed because a gated run failed with stage `container`. Every other gate failure, including unready gate prerequisites, SHALL keep its existing reason. Metadata that can carry this reason SHALL have schema version 5 for a PV unit and 6 for a prune unit.

#### Scenario: Container stopped during a gated run

- **WHEN** a unit's gated run fails because its container stopped
- **THEN** the metadata records reason `container` and that run's outcome as `fail: container`

#### Scenario: Unit whose container was not started

- **WHEN** a unit's gate fails because an earlier container's removal is unconfirmed
- **THEN** the unit is held with reason `container` and its detail names the unconfirmed container

#### Scenario: Prerequisites not ready

- **WHEN** a unit's gate fails because the sandbox probe failed
- **THEN** the unit is held with reason `gate`

#### Scenario: Prune unit

- **WHEN** a prune's gated run fails because its container could not be created
- **THEN** the prune entry records reason `container` and schema version 6

## MODIFIED Requirements

### Requirement: Held entry metadata

The metadata file SHALL be JSON with a schema version. For a PV unit it SHALL record:

- the package, PV, technique, and path (full or reuse);
- the lanes gated and each run's outcome;
- why it was held (`gate`, `container`, `publish`, `verify`, `interrupted`, `halted`, `cycle`, or `stale-gate`);
- the base `HEAD` commit;
- the planned release identities and their associated assets, and what is known about each asset's publication;
- the run id and time.

#### Scenario: Verify failure after publish

- **WHEN** a unit is held because its published asset failed verification
- **THEN** the metadata records reason `verify` and that the asset was published

#### Scenario: Gate failure before publish

- **WHEN** a unit is held because a gated run failed while its container was running
- **THEN** the metadata records reason `gate`, each run's `fail: <stage>` or skip outcome, and that nothing was published

#### Scenario: Stale gate after publishing

- **WHEN** a unit is held with reason `stale-gate` after its assets were published
- **THEN** the metadata records reason `stale-gate`, the outcomes of both gates, and that the assets were published

#### Scenario: Re-gate fails after publishing

- **WHEN** a unit's assets were published and its re-gate then fails a gated run in its package step
- **THEN** the unit is held with reason `gate`
- **AND** the metadata records that the assets were published
