# held-units Specification

## Purpose

Save an `update` unit's uncommitted work for later inspection, and a future `resume`, before rolling the overlay back, so a failed or stopped unit leaves the worktree clean without losing anything.

## Requirements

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

### Requirement: Held entry location

A PV unit held entry SHALL be written at `<cache>/mndz/overlay-manager/held/<run-id>/<category>/<pn>-<pv>/`. `<cache>` is `XDG_CACHE_HOME` when set and non-empty, otherwise `$HOME/.cache`. `<run-id>` is the `update` run id.

#### Scenario: Default cache home

- **WHEN** `XDG_CACHE_HOME` is unset, `HOME` is `/home/op`, and unit `dev-util/hk-2.13.0` is held in run `20261117T101500-0800-4242.a8f3`
- **THEN** its entry is `/home/op/.cache/mndz/overlay-manager/held/20261117T101500-0800-4242.a8f3/dev-util/hk-2.13.0/`

### Requirement: Held entry contents

A held entry SHALL contain:

- a patch of the unit's overlay changes against `HEAD`, applicable with `git apply`, including renames, deletions, binary changes, and md5-cache entries;
- every distfile the unit built for publishing;
- copies of its gated runs' logs, when any ran;
- a metadata file.

#### Scenario: Patch restores the unit

- **WHEN** the held patch is applied with `git apply` to the same `HEAD`
- **THEN** the package directory and its md5-cache entries match what the unit had before rollback

#### Scenario: Built tarball is kept

- **WHEN** a full-path unit is held after its gate failed
- **THEN** its built distfile is in the entry and has the hashes recorded in the patched Manifest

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

### Requirement: Rollback only after a complete capture

The program SHALL roll a unit back only after its held entry is completely written. If writing the entry fails, the program SHALL leave the unit's overlay changes in place. It SHALL log an error naming the unit's changed paths and why the capture failed.

#### Scenario: Cache disk full

- **WHEN** writing the held entry fails because the cache filesystem is full
- **THEN** the unit's renamed ebuild and Manifest remain in the worktree
- **AND** the error says the work was not rolled back and names the paths

### Requirement: Rollback touches only the unit's paths

Rollback SHALL restore exactly the paths the unit changed to their `HEAD` state, in the worktree and the index, and SHALL remove files the unit created. Other paths SHALL NOT be changed.

#### Scenario: Renamed ebuild restored

- **WHEN** a held unit had renamed `hk-2.12.0.ebuild` to `hk-2.13.0.ebuild`
- **THEN** after rollback `hk-2.12.0.ebuild` exists as at `HEAD` and `hk-2.13.0.ebuild` does not

#### Scenario: Other packages untouched

- **WHEN** a unit is rolled back while another package has uncommitted work in progress
- **THEN** the other package's files are unchanged

### Requirement: Interrupted units are held

When `update` receives an interrupt or termination signal, or its terminal hangs up while hangups are not ignored, each unit with uncommitted overlay changes SHALL be held with reason `interrupted` before the program exits. A unit whose overlay commit already exists SHALL NOT be held. A second stop press SHALL NOT prevent holding. Only the third press, which exits at once, MAY leave a unit's overlay changes in place without holding it.

#### Scenario: Ctrl-C during a gated run

- **WHEN** the operator presses Ctrl-C while `dev-util/hk-2.13.0` is being gated
- **THEN** its smoke container is removed, it is held with reason `interrupted`, and `dev-util/hk` matches `HEAD`

#### Scenario: Terminal closed during a gated run

- **WHEN** the operator closes the terminal running `update` while `dev-util/hk-2.13.0` is being gated
- **THEN** its smoke container is removed, it is held with reason `interrupted`, and `dev-util/hk` matches `HEAD`

#### Scenario: Hangup ignored under nohup

- **WHEN** `update` was started under `nohup` and its terminal closes while `dev-util/hk-2.13.0` is being gated
- **THEN** `dev-util/hk-2.13.0` is not held because of the hangup and its gate continues

#### Scenario: Second Ctrl-C still holds

- **WHEN** the operator presses Ctrl-C twice while `dev-util/grok-bot-bin-1.11.1` and `dev-util/kiro-cli-bin-3.10.2` are being gated
- **THEN** both are held with reason `interrupted`
- **AND** `dev-util/grok-bot-bin` and `dev-util/kiro-cli-bin` match `HEAD`

#### Scenario: Abandoned shutdown leaves changes in place

- **WHEN** the operator presses Ctrl-C a third time before `dev-util/kiro-cli-bin-3.10.2` has been held
- **THEN** `dev-util/kiro-cli-bin` keeps its uncommitted overlay changes
- **AND** the next `update` that selects `dev-util/kiro-cli-bin` names it, leaves its files as they are, and exits with status `1`

### Requirement: Held entries are reported

For each held unit, the error SHALL name the held entry's path and the reason it was held.

#### Scenario: Error names the entry

- **WHEN** unit `dev-util/hk-2.13.0` is held
- **THEN** the logged error contains the path of its held entry

### Requirement: Held entries are kept

The program SHALL NOT delete or prune held entries. `eclean` SHALL NOT remove them.

#### Scenario: eclean leaves held entries

- **WHEN** the operator runs `eclean`
- **THEN** every directory under `held/` is unchanged

#### Scenario: Retry keeps the earlier entry

- **WHEN** a unit held in one run is held again in a later run
- **THEN** both runs' entries exist

### Requirement: Publication failure records release outcomes

A `publish` hold SHALL record the planned tags and asset basenames, identify the failed stage and tag, and distinguish completed, failed, and unattempted release cycles. It SHALL report observed cleanup and mark uncertain remote results as uncertain. Cleanup of a release SHALL record separately whether the release was deleted and whether its git tag was deleted, kept, or left in an unconfirmed state. Recording the outcome SHALL use observations from the current attempt.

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

#### Scenario: Tag deletion is not confirmed

- **WHEN** cleanup deletes the release and the request that deletes its tag fails
- **THEN** the hold records the release as deleted and the tag as unconfirmed, and marks the remote outcome as uncertain

#### Scenario: A wrong leftover tag stops publication

- **WHEN** publishing stops because a leftover tag names another commit
- **THEN** the hold records release creation as the failed stage, and the remote outcome as not uncertain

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
