# Spec Delta

## MODIFIED Requirements

### Requirement: sbcl.version floor probe

For each candidate package version under `DepsAndAssets Sbcl`, the library SHALL read the raw file `sbcl.version` at the corresponding upstream tag (repository root). The trimmed content SHALL be parsed as a dotted numeric version floor. An unparseable or missing file SHALL make that candidate unreadable as specified by `runtime-lanes`: it is skipped when it is not in the overlay, and it fails the plan when it is. Any other fetch failure SHALL fail the plan as specified by `runtime-lanes`.

#### Scenario: Floor from tag

- **WHEN** tag `v0.18.0` has `sbcl.version` containing `2.6.4`
- **THEN** the requirement floor for that candidate is `2.6.4`

#### Scenario: A failed fetch fails the plan

- **WHEN** fetching `sbcl.version` for the newest `dev-util/autolith` tag fails with HTTP 503
- **THEN** the plan fails with that error and no older version is selected in its place

#### Scenario: A newer tag has no floor

- **WHEN** the newest `dev-util/autolith` tag is not in the overlay and has no `sbcl.version` (HTTP 404)
- **THEN** that version is skipped and an older version may be selected
