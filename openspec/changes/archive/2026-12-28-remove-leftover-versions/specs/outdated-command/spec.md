# Spec Delta

## MODIFIED Requirements

### Requirement: Outdated stdout format

For each non-`DepsAndAssets` package whose local PV is strictly less than the fetched remote PV, the program SHALL write one line `category/package LOCAL -> REMOTE` to standard output, in PV form (no leading `v`, optional `-rN` on local). `leftover-versions` specifies the `PV -> removed` lines of such a package. `DepsAndAssets` packages SHALL follow the runtime-lane outdated reporting requirement, and packages with release channels SHALL follow `release-channels`. A package with nothing to report SHALL NOT produce a line.

#### Scenario: GitMv outdated single line

- **WHEN** a GitMv package is outdated from `1.0` to `1.1`
- **THEN** stdout contains one unlabeled `LOCAL -> REMOTE` line

#### Scenario: Channel package lines

- **WHEN** `dev-util/claude-code-bin` holds `2.1.354` and `2.1.345`, `latest` reports `2.1.355` and `stable` reports `2.1.345`
- **THEN** stdout contains exactly `dev-util/claude-code-bin 2.1.354 -> 2.1.355 (latest)` for that package

## REMOVED Requirements

### Requirement: Outdated reports ebuild removals apply would perform

**Reason**: It forbids removal lines for `GitMvAndManifest` packages, whose unneeded versions `update` now removes.

**Migration**: The rules for `DepsAndAssets` packages continue unchanged in "Outdated lists DepsAndAssets removals" and "Outdated does not guess DepsAndAssets removals". `leftover-versions` has the rules for `GitMvAndManifest` packages.

## ADDED Requirements

### Requirement: Outdated lists DepsAndAssets removals

For each `DepsAndAssets` package, `outdated` SHALL print `category/package PV -> removed` for each non-live local PV that is absent from the plan it displays and that no other on-disk ebuild requires. A same-run plan of another package SHALL NOT count. Several revisions of one PV SHALL give one line, without a revision, a lane label or an assets marker. These lines SHALL follow the gap lines, precede a provider-refuse line, and be in ascending PV order.

#### Scenario: Prune-only package prints a removal line

- **WHEN** a `DepsAndAssets` package's displayed plan selects only an installed PV and another non-live local PV is absent from that plan and no on-disk ebuild requires the absent PV
- **THEN** stdout includes `category/package PV -> removed` for the absent PV
- **AND** the program does not omit the package as current

#### Scenario: Pinned PV is not reported removed

- **WHEN** the displayed plan's unique set omits `6.6.1` and a remaining on-disk ebuild still requires that PV
- **THEN** stdout does not include a `6.6.1 -> removed` line for that package

#### Scenario: Removals follow gaps and precede the refuse line

- **WHEN** `outdated` checks a Bun consumer whose hypothetical plan has a lane gap and a removable local PV, and the provider is not in the check set so a refuse line is emitted
- **THEN** the lane gap line appears before the `PV -> removed` line
- **AND** the `PV -> removed` line appears before the `category/package:` refuse line

### Requirement: Outdated does not guess DepsAndAssets removals

When the displayed plan of a `DepsAndAssets` package has a removal candidate and the program cannot read or parse which versions other ebuilds require, it SHALL emit an error-class report for that package and SHALL NOT print a removal line for it. It SHALL still print the gap lines and the provider-refuse line that the plan requires.

#### Scenario: Keep-set failure does not guess a removal

- **WHEN** the displayed plan has a removal candidate and the keep decision fails
- **THEN** the package check emits an error-class report
- **AND** stdout does not include a `-> removed` line for that package
