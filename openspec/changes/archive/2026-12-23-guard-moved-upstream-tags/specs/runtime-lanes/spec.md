# Spec Delta

## MODIFIED Requirements

### Requirement: Candidate versions overlay union newer

Given at least one non-live local ebuild for the package, the library SHALL form the candidate PV set as: all non-live local package PVs, union all comparable upstream package versions that are strictly greater than the maximum non-live local PV and, for a GitHub source, have a full release as specified by `upstream-tag-guard`. The library SHALL NOT automatically include upstream versions older than every local non-live PV solely to satisfy a ceiling. Live ebuilds SHALL NOT contribute local PVs.

#### Scenario: Local plus newer only

- **WHEN** overlay has non-live PV `1.4.1` and upstream has `1.4.0`, `1.4.1`, `1.5.0`, and `1.6.0`
- **THEN** candidates include `1.4.1`, `1.5.0`, and `1.6.0` and do not require `1.4.0`

#### Scenario: No non-live local

- **WHEN** the package has no non-live local ebuild
- **THEN** candidate formation fails planning for `DepsAndAssets` without inventing a bootstrap set

#### Scenario: Newer tag without a release

- **WHEN** overlay has non-live PV `1.4.1`, and upstream has released `1.5.0` and only tagged `1.6.0`
- **THEN** candidates include `1.4.1` and `1.5.0` and not `1.6.0`
