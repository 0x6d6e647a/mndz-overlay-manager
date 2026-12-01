# Spec Delta

## MODIFIED Requirements

### Requirement: Held entry location

A PV unit held entry SHALL be written at `<cache>/mndz/overlay-manager/held/<run-id>/<category>/<pn>-<pv>/`. `<cache>` is `XDG_CACHE_HOME` when set and non-empty, otherwise `$HOME/.cache`. `<run-id>` is the `update` run id.

#### Scenario: Default cache home

- **WHEN** `XDG_CACHE_HOME` is unset, `HOME` is `/home/op`, and unit `dev-util/hk-2.13.0` is held in run `20261117T101500-0800-4242.a8f3`
- **THEN** its entry is `/home/op/.cache/mndz/overlay-manager/held/20261117T101500-0800-4242.a8f3/dev-util/hk-2.13.0/`

### Requirement: Held entry metadata

The metadata file SHALL be JSON with a schema version. For a PV unit it SHALL record:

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

### Requirement: Prune held entries have a package-level identity

A held prune SHALL use `<cache>/mndz/overlay-manager/held/<run-id>/<category>/<pn>/prune/`, with cache resolution as for PV entries. Its versioned metadata SHALL identify the package and prune unit, base commit, deleted paths, retained PVs, planned lanes and outcomes, reason, run id, and time. It SHALL record no planned assets or releases and SHALL NOT invent a PV or full/reuse path.

#### Scenario: Prune gate failure

- **WHEN** a prune of `dev-util/beads` fails a retained PV's smoke run
- **THEN** the prune entry records its deletions, retained PV outcomes, gate reason, and logs without claiming a newly created PV or published assets

### Requirement: Prune interruptions are captured from first deletion

Prune recovery SHALL be registered before its first deletion. On interruption or publishing halt after mutation and before commit, the unit SHALL be held with the matching reason, including the deletion patch and available gate logs, before safe rollback. An incomplete capture or unsafe restoration SHALL preserve affected changes and report their paths.

#### Scenario: Interrupted during Manifest preparation

- **WHEN** interruption follows deletion but precedes Manifest completion
- **THEN** the prune patch is captured and the unit's changes are safely restored
- **AND** earlier committed units and unrelated changes remain intact

#### Scenario: Hold cannot be written

- **WHEN** capture fails after prune deletion
- **THEN** the affected changes remain in place and the error names their paths and the capture failure
