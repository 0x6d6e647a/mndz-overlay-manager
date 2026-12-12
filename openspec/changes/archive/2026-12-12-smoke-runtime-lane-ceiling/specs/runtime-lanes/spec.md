# Spec Delta

## ADDED Requirements

### Requirement: Revision-aware runtime ceilings

For Go, Npm, Bun, Cargo and Sbcl, the manager SHALL break ties between equal eligible upstream runtime versions by highest Gentoo revision, treating an omitted revision as zero. This ordering SHALL apply within each architecture and tier, across the Rust union and when distinguishing smoke ceilings. Upstream update comparison SHALL continue to ignore revisions.

#### Scenario: Discovery order is immaterial

- **WHEN** the highest eligible versions are 26.14.0, 26.14.0-r10 and 26.14.0-r2
- **THEN** the ceiling is 26.14.0-r10 in every discovery order

#### Scenario: A revision separates plain and tilde

- **WHEN** an ebuild serves both lanes with plain ceiling 26.14.0 and tilde ceiling 26.14.0-r1
- **THEN** smoke plans distinct runs for the two ceilings

#### Scenario: Source Rust wins a revision tie

- **WHEN** the eligible rust-bin tip is 1.100.0 and the rust tip is 1.100.0-r1
- **THEN** the Cargo union ceiling is 1.100.0-r1
