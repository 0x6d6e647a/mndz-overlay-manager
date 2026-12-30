# Spec Delta

## MODIFIED Requirements

### Requirement: Newest-first go.mod probing with early exit

When resolving `go` directives for Go tree-lane planning, the library SHALL consider comparable upstream package versions in newest-first PV order (the order produced by the list-comparable versions capability). For each version in that order, the library SHALL fetch and parse `go.mod` (honoring the configured subdirectory). After each parseable `go_req`, the library SHALL use that version as a candidate for lane selection. The library SHALL stop fetching further older versions once every lane that has a Go ceiling has a target package PV equal to the maximum version among probed candidates with `go_req ≤` that lane’s ceiling, or when the version list is exhausted. A version whose tag has a missing or unparseable `go` directive SHALL be skipped (no candidate), or stop probing and fail the plan when it is in the overlay. When fetching a `go.mod` fails for a reason other than HTTP 404, probing SHALL stop and the plan SHALL fail as specified by `runtime-lanes`. Lane targets produced by early-exit probing SHALL match the targets produced by probing every listed version and then applying the same max-under-ceiling selection rules. Lanes without a ceiling SHALL remain without a target. Probes for a single package plan SHALL proceed one version at a time (sequential).

#### Scenario: Tip fills all ceilinged lanes

- **WHEN** the newest comparable version has a parseable `go_req` that is ≤ every lane’s Go ceiling
- **THEN** planning does not fetch `go.mod` for older versions after that tip probe, and every ceilinged lane targets that tip PV

#### Scenario: Plain needs an older PV than tilde

- **WHEN** a newer version’s `go_req` exceeds the plain ceiling but not the tilde ceiling, and an older version’s `go_req` is ≤ the plain ceiling
- **THEN** the tilde lane targets the newer version, the plain lane targets that older version, and versions older than the plain target are not probed once all ceilinged lanes are filled

#### Scenario: Early-exit targets match full probe

- **WHEN** the same ceilings and the same `go.mod` contents per tag are available
- **THEN** early-exit newest-first probing yields the same lane target PVs as probing every listed version and then selecting max-under-ceiling per lane

#### Scenario: Unparseable tip is skipped

- **WHEN** the newest version is not in the overlay and has no parseable `go` directive, and an older version does
- **THEN** planning continues to older versions until lanes are filled or the list ends

#### Scenario: A failed fetch stops probing

- **WHEN** fetching the newest version's `go.mod` fails with HTTP 503
- **THEN** the plan fails with that error and planning does not continue to older versions

#### Scenario: A missing go.mod is skipped

- **WHEN** the newest version is not in the overlay and its tag has no `go.mod` (HTTP 404), and an older version has one
- **THEN** planning continues to older versions

#### Scenario: An overlay version has no go.mod

- **WHEN** probing reaches a version that is in the overlay and its tag has no `go.mod` (HTTP 404)
- **THEN** the plan fails with an error that names the version and the missing `go.mod`

## REMOVED Requirements

### Requirement: Concurrent go.mod version probes under work budget

**Reason**: There is no work budget any more. The rest of the requirement repeats "Newest-first go.mod probing with early exit", which says that one plan reads one version at a time and gets the same lane targets as a full probe.

**Migration**: None.
