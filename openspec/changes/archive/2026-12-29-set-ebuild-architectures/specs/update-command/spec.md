# Spec Delta

## MODIFIED Requirements

### Requirement: Go tree-lane update stdout

For `DepsAndAssets` packages, successful update stdout SHALL emit lane-labeled lines as defined for runtime-lane reporting (including runtime package name in the label). An architecture-only revision SHALL print the line of `ebuild-architectures` instead. When a success line corresponds to a PV materialized via the **reuse** path, the program SHALL append the token ` [assets reused]` to that line. Lines for PVs materialized via the full build+publish path SHALL NOT include that token.

#### Scenario: Reuse token

- **WHEN** a planned PV is materialized via reuse of an existing release asset
- **THEN** each success stdout line for that PV includes the substring ` [assets reused]`

#### Scenario: Architecture-only revision

- **WHEN** `update` pushes a revision whose only change is its architectures
- **THEN** stdout has exactly the line that `outdated` printed for it
