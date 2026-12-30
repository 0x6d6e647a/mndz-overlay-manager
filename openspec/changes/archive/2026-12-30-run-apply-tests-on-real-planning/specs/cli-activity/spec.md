# Spec Delta

## ADDED Requirements

### Requirement: Step progress of long package work

With indicators enabled, long package pipelines SHALL update the current step name, completed count and total as work proceeds. This includes Go tree-lane planning in `outdated` and multi-phase work in `update` phase 1. For each `DepsAndAssets` Go version, materialization SHALL show the ordered steps of the selected build or reuse path. The total of a package's row in the apply phase SHALL count the steps of building and publishing, and no steps of the plan phase.

#### Scenario: Step total of a row in the apply phase

- **WHEN** planning has finished and apply probes for a release asset
- **THEN** the total is the full-path upper bound for the versions to materialize, without the completed planning steps
- **AND** the row may show `probing release asset` without advancing the completed count
- **AND** selecting reuse for a version reduces the total to reflect the remaining work

#### Scenario: GitMvAndManifest reaches smoke testing

- **WHEN** `GitMvAndManifest` work finishes regenerating the Manifest and md5-cache
- **THEN** the row shows a `smoke testing` step

#### Scenario: Go outdated check advances steps during planning

- **WHEN** the user runs `outdated` with indicators enabled on a `DepsAndAssets` Go package whose plan probes multiple upstream versions
- **THEN** the package row’s step progress advances through planning work (including version probes) with updating step names rather than remaining on a single static label for the whole check

#### Scenario: Full path advances through vendor and publish sub-steps

- **WHEN** indicators are enabled and apply builds and publishes a new vendor tarball for a package PV
- **THEN** the package row’s step progress advances through cloning, go mod download, compressing the tarball, regenerating the manifest, smoke testing, committing assets, pushing assets, uploading the release asset, and verifying the published asset (or equivalent short names with the same intent) rather than remaining on a single `vendoring` or `publishing assets` label for those phases
- **AND** the row may include host Go version checks under `go mod download`, hashing and sidecar writes under `committing assets`, and GitHub release creation under `uploading release asset`

#### Scenario: Reuse path advances through reuse sub-steps only

- **WHEN** indicators are enabled and apply reuses an existing vendor release asset for a package PV
- **THEN** the package row’s step progress advances through reusing the release asset, verifying the vendor asset, regenerating the manifest, and smoke testing, and does not show full-path vendoring or publishing step names for that PV

## MODIFIED Requirements

### Requirement: Reuse path progress status strings

With indicators enabled, each `DepsAndAssets` Go version that reuses a vendor asset SHALL show `reusing release assets` and `verifying vendor asset` in order, followed by Manifest regeneration. Its row SHALL NOT claim `vendoring`, `publishing assets` or any build-only step. Versions built and published by the same package SHALL show the full sequence defined in “Step progress of long package work”.

#### Scenario: Reuse statuses on progress row

- **WHEN** indicators are enabled and apply reuses an existing vendor release asset for a package PV
- **THEN** the package row’s current step or status text indicates release-asset reuse and verification rather than vendoring or publishing assets

#### Scenario: Full path shows fine-grained vendor and publish statuses

- **WHEN** indicators are enabled and apply builds and publishes a new vendor tarball for a package PV
- **THEN** the package row’s current step or status text reflects the active sub-phase among cloning, go mod download, compression, assets commit, assets push, release upload, and manifest regeneration (not a single frozen `vendoring` label for the entire build and not a single frozen `publishing assets` label for the entire publish)

## REMOVED Requirements

### Requirement: Step telemetry for long package pipelines

**Reason**: Its scenario "Planning and materialization share a step total" describes a total that `update` never showed. The plan phase has its own rows, and a row in the apply phase starts at zero.

**Migration**: None for the operator. "Step progress of long package work" replaces it, with the correct total and all other scenarios unchanged.
