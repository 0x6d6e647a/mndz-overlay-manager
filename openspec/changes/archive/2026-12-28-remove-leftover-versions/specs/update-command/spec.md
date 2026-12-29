# Spec Delta

## MODIFIED Requirements

### Requirement: Update stdout for successful bumps

For each non-`DepsAndAssets` package successfully updated, committed, and pushed, the program SHALL write one version line `category/package LOCAL -> REMOTE` to standard output, in the version form of `outdated` (PV, no leading `v`). `DepsAndAssets` packages SHALL follow the runtime-lane update stdout requirement, which allows several labeled lines. `leftover-versions` specifies the lines for removed versions. Work that is soft-skipped, hard-failed, or held SHALL NOT produce a line.

#### Scenario: GitMv single line

- **WHEN** a GitMv package updates from `1.0` to `1.1`
- **THEN** stdout contains exactly one success line without a runtime-lane label

#### Scenario: Push failure prints no success line

- **WHEN** a GitMv package commits `1.1` and the overlay push fails
- **THEN** stdout contains no success line for that package
