# Spec Delta

## MODIFIED Requirements

### Requirement: Units are held instead of left dirty

A unit SHALL be held when it has changed overlay files and has not committed, and one of these happens: its gate fails, its post-gate assets publication fails, the verification of its published assets fails, the command is interrupted, publishing halted, or it is in a dependency cycle. Holding means saving its work, then rolling its overlay changes back.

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

### Requirement: Held entry metadata

The metadata file SHALL be JSON with a schema version. It SHALL record:

- the package, PV, technique, and path (full or reuse);
- the lanes gated and each run's outcome;
- why it was held (`gate`, `publish`, `verify`, `interrupted`, `halted`, or `cycle`);
- the base `HEAD` commit;
- the planned release identities and their associated assets, and what is known about each asset's publication;
- the run id and time.

#### Scenario: Verify failure after publish

- **WHEN** a unit is held because its published asset failed verification
- **THEN** the metadata records reason `verify` and that the asset was published

#### Scenario: Gate failure before publish

- **WHEN** a unit is held because its gate failed
- **THEN** the metadata records reason `gate`, each run's `fail: <stage>` or skip outcome, and that nothing was published

## ADDED Requirements

### Requirement: Publication failure records release outcomes

A `publish` hold SHALL record the planned tags and asset basenames, identify the failed stage and tag, and distinguish completed, failed, and unattempted release cycles. It SHALL report observed cleanup and mark uncertain remote results as uncertain. Recording the outcome SHALL use observations from the current attempt.

#### Scenario: Crates release survives a failed secondary upload

- **WHEN** the crates release completes and the rusty_v8 upload fails with unconfirmed cleanup
- **THEN** the hold records the crates release as completed and the rusty_v8 release as failed at upload with an uncertain remote outcome

#### Scenario: Assets commit succeeds before assets push fails

- **WHEN** a signed assets commit succeeds and the assets push for that release fails
- **THEN** the hold identifies the completed commit stage and failed push stage for that tag
- **AND** release upload for that tag was unattempted

#### Scenario: Capture of publication failure fails

- **WHEN** the held entry cannot be written completely after an assets publication failure
- **THEN** the overlay changes remain in place, no overlay commit is made, and the error names the changed paths and capture failure
