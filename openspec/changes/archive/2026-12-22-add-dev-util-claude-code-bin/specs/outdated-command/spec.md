# Spec Delta

## ADDED Requirements

### Requirement: Unsupported packages are not fetched

For a package whose technique is `Unsupported`, `outdated` SHALL NOT fetch its update source, SHALL NOT write a stdout line, and SHALL NOT log a soft warning for it. The package SHALL still count as checked: its progress row finishes and the exit status is unaffected.

#### Scenario: Font package without tags

- **WHEN** `outdated media-fonts/craft-fonts` runs
- **THEN** no request is made to GitHub for `storytold/craft-fonts`
- **AND** stdout is empty, no warning is logged for the package, and the exit status is `0`

#### Scenario: Key package

- **WHEN** `outdated` checks every package
- **THEN** it writes no line and no warning for `sec-keys/openpgp-keys-anthropic-claude-code`

## MODIFIED Requirements

### Requirement: Outdated stdout format

For each non-`DepsAndAssets` package whose local PV is strictly less than the fetched remote PV, the program SHALL write exactly one line to standard output of the form `category/package LOCAL -> REMOTE`, where `LOCAL` and `REMOTE` are pretty-rendered ebuild versions in PV form (no leading `v`, optional `-rN` on local when present). For `DepsAndAssets` packages, stdout lines SHALL follow the runtime-lane outdated reporting requirement (possibly multiple lines and lane labels) instead of a single latest-only comparison. For a `GitMvAndManifest` package whose policy names release channels, stdout lines SHALL follow `release-channels` (one labelled line per channel gap, then `PV -> removed` lines) instead of a single latest-only comparison. Packages that are up to date under their applicable rules SHALL NOT produce a stdout line.

#### Scenario: GitMv outdated single line

- **WHEN** a GitMv package is outdated from `1.0` to `1.1`
- **THEN** stdout contains one unlabeled `LOCAL -> REMOTE` line

#### Scenario: Channel package lines

- **WHEN** `dev-util/claude-code-bin` holds `2.1.354` and `2.1.345`, `latest` reports `2.1.355` and `stable` reports `2.1.345`
- **THEN** stdout contains exactly `dev-util/claude-code-bin 2.1.354 -> 2.1.355 (latest)` for that package
