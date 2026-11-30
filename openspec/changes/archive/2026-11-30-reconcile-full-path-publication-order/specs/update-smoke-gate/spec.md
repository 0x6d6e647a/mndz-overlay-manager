# Spec Delta

## MODIFIED Requirements

### Requirement: Gate order within a unit

For each unit the order SHALL be:

1. Build all full-path distfiles and seed them into the manager distfile directory, obtain the required published assets for reuse, or rename the ebuild for GitMv.
2. Write the ebuild as applicable, run `ebuild … manifest`, check the Manifest digests against the local inputs for the managed assets, and run package `egencache`.
3. Run the smoke gate with the per-unit overlay snapshot. Stage all distfiles the unit will publish. Reuse gates use the existing release.
4. For the full path, publish assets and then verify the published downloads as specified by `assets-publish`.
5. Create the signed overlay commit.
6. Push the overlay as specified by `overlay-push`.

A unit SHALL NOT reach a later step after an earlier one failed.

#### Scenario: Manifest precedes publish

- **WHEN** a full-path unit runs
- **THEN** its Manifest is regenerated from the locally built distfile before the gate and before any assets sidecar, commit, push, or release for that unit

#### Scenario: Gate failure stops the unit

- **WHEN** a unit's gate fails
- **THEN** the unit performs no assets publish, verification, overlay commit, or overlay push
