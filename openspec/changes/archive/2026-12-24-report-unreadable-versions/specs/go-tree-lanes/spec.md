# Spec Delta

## MODIFIED Requirements

### Requirement: Lane targets from upstream go.mod

For a `DepsAndAssets` Go package, given the Go ceilings for all discovered arches and a list of candidate package versions (non-live overlay PVs union upstream versions newer than max overlay PV, as defined by `runtime-lanes`), the program SHALL determine each lane’s target package PV as the maximum version `v` such that the package’s `go.mod` `go` directive at that version’s tag is parseable and `go_req(v) ≤` that lane’s Go ceiling (using the same Go version comparison rules as host-vs-go.mod gating). The `go.mod` path SHALL honor the package’s configured subdirectory (repository root when unset). A version whose tag has a missing or unparseable `go` directive SHALL be skipped for selection, or fail the plan when it is in the overlay, as `runtime-lanes` specifies for unreadable versions. A `go.mod` that could not be fetched for a reason other than HTTP 404 is not missing and SHALL fail the plan as specified by `runtime-lanes`. A lane with no ceiling or no qualifying package version SHALL have no target.

#### Scenario: Older PV under plain ceiling

- **WHEN** candidates include `0.82.0` requiring go `1.26.3` and `0.84.0` requiring go `1.26.5`, and the amd64 plain ceiling is `1.26.3`
- **THEN** the `(dev-lang/go amd64)` lane target is `0.82.0` and not `0.84.0`

#### Scenario: Tilde ceiling admits newer PV

- **WHEN** the same versions apply and the amd64 tilde ceiling is `1.26.5` or newer
- **THEN** the `(dev-lang/go ~amd64)` lane target is `0.84.0`

#### Scenario: Subdirectory go.mod

- **WHEN** policy configures go.mod subdirectory `go` (as for dolt)
- **THEN** go_req probes read `go/go.mod` at each candidate tag

### Requirement: Newest-first go.mod probing with early exit

When resolving `go` directives for Go tree-lane planning, the library SHALL consider comparable upstream package versions in newest-first PV order (the order produced by the list-comparable versions capability). For each version in that order, the library SHALL fetch and parse `go.mod` (honoring the configured subdirectory) subject to the process work budget. After each parseable `go_req`, the library SHALL use that version as a candidate for lane selection. The library SHALL stop fetching further older versions once every lane that has a Go ceiling has a target package PV equal to the maximum version among probed candidates with `go_req ≤` that lane’s ceiling, or when the version list is exhausted. A version whose tag has a missing or unparseable `go` directive SHALL be skipped (no candidate), or stop probing and fail the plan when it is in the overlay. When fetching a `go.mod` fails for a reason other than HTTP 404, probing SHALL stop and the plan SHALL fail as specified by `runtime-lanes`. Lane targets produced by early-exit probing SHALL match the targets produced by probing every listed version and then applying the same max-under-ceiling selection rules. Lanes without a ceiling SHALL remain without a target. Probes for a single package plan SHALL proceed one version at a time (sequential), each gated by the work budget; unbounded concurrent probing of all tags for one plan is not required.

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
