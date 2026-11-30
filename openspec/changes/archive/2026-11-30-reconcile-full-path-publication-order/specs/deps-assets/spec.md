# Spec Delta

## ADDED Requirements

### Requirement: Shared per-unit materialize and publication order

For each planned PV that needs work under `DepsAndAssets`, update SHALL first classify a per-PV expected route. A PV that is not forced full and has an existing release containing every required primary and companion asset SHALL be `ExpectedReuse`. A PV whose release tag is absent SHALL be `ExpectedFull`. An existing partial release, or any existing release for a forced-full PV, SHALL hard-fail the package because the manager does not mutate a pre-existing release tag.

For an admitted `ExpectedReuse` unit, the program SHALL reuse all required assets, rewrite overlay ebuild content (parameterized assets SRC_URI, planned KEYWORDS, and runtime field from the ecosystem requirement), run `ebuild ... manifest`, verify exact Manifest SHA512 records against downloaded bytes, and gate the unit using the published release. For an admitted `ExpectedFull` unit, the program SHALL run the ecosystem materializer, seed the local distfiles for Manifest generation, and complete overlay preparation and local Manifest verification before the gate. The program SHALL follow the publication, verification, signed commit, and push order in `update-smoke-gate`, and complete each successful unit before starting the next PV of the same package. Host language runtime gates SHALL apply only to full units and Cargo full path SHALL NOT require host rustc.

The classified expected route SHALL survive disk/image admission and be passed into mutation, including plans reclassified after an overlay wait edge. Immediately before each PV unit, the program SHALL revalidate that `ExpectedReuse` still has the complete release and `ExpectedFull` still has no release tag. A mismatch or lookup error SHALL hard-fail instead of switching routes after admission.

When multiple planned PVs need work in one package apply, the program SHALL sequence **missing** PVs before pure **content-fix** units, with stable ascending PV order in each group. Template paths SHALL come from the canonical initial non-live inventory and SHALL be validated before read; an earlier PV write SHALL NOT replace a later unit's planned cross-PV fallback.

#### Scenario: Overlay preparation and gate precede full-path publication

- **WHEN** the unit was admitted `ExpectedFull` and the overlay has yet to be prepared
- **THEN** the unit performs no assets publication
- **AND** publication proceeds only after overlay preparation and a passed gate covering all staged distfiles

#### Scenario: Reuse skips rebuild

- **WHEN** release tag `{pn}-{pv}` contains every required asset, the PV is not forced full, and it was admitted `ExpectedReuse`
- **THEN** apply does not rebuild the assets and does not create a new release for that tag

#### Scenario: Missing PV sequenced before content-fix

- **WHEN** the same package needs both a missing planned PV and a content fix on a lower local PV in one update
- **THEN** the missing PV unit runs first but its write does not replace the later unit's initial-inventory template selection

#### Scenario: Existing non-reusable tag hard-fails before admission

- **WHEN** the target tag is partial or the PV is forced full despite an existing complete release
- **THEN** update hard-fails that package before disk/image admission and does not run either materialize route

#### Scenario: Release route change does not switch paths

- **WHEN** release state no longer matches an admitted PV's expected route at the pre-unit recheck
- **THEN** that PV hard-fails rather than switching from reuse to full or full to reuse

## REMOVED Requirements

### Requirement: Shared materialize spine

**Reason**: The replacement retains route admission, revalidation, and PV sequencing while aligning its publication order with the smoke gate.
**Migration**: Follow Shared per-unit materialize and publication order.
