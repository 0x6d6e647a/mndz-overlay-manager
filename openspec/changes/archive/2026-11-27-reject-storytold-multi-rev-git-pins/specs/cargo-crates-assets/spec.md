# Cargo crates assets delta

## ADDED Requirements

### Requirement: Preflight GitTag lock checkout conflicts

For each planned `CargoGitTag` PV that needs update work, the manager SHALL inspect the selected revision's committed lock before container admission. It SHALL hard-fail the unit when a crate name has distinct locked git commits that survive package-specific handling and are outside the verified pdfcraft compatibility exception.

#### Scenario: Affected craft releases fail before containers

- **WHEN** an update selects pdfcraft 0.22.0, deckcraft 0.19.1, and effectcraft 0.25.1 for work
- **THEN** each package hard-fails before clone or container admission
- **AND** the run exits 1 and starts zero containers

#### Scenario: A published asset is available

- **WHEN** an in-scope PV needs work and can reuse a published crates asset
- **THEN** the selected lock is still checked before the reuse path runs

#### Scenario: Codex filtering can affect the result

- **WHEN** a potential conflict in the Codex lock could be removed by its existing target-specific filter
- **THEN** the manager decides that conflict from the post-filter literal

#### Scenario: The lock is unavailable

- **WHEN** the selected lock cannot be fetched or parsed
- **THEN** the unit fails before container admission with a lock error identifying the source ref and path

### Requirement: Validate literal GitTag checkout conflicts

A `CargoGitTag` update SHALL inspect literal `GIT_CRATES` entries before shell evaluation can collapse duplicate keys. It SHALL hard-fail when one key maps to distinct checkout values, subject to the verified pdfcraft compatibility exception. Full-path validation SHALL run after package-specific filtering and before crate packing. Reuse validation SHALL run before ebuild write and Manifest regeneration.

#### Scenario: The generator emits a conflicting literal

- **WHEN** the selected lock passes preflight but generated ebuild text has a surviving conflicting key
- **THEN** the unit fails before packing, Manifest, smoke, or publication

#### Scenario: A reused ebuild contains a conflict

- **WHEN** asset reuse would carry forward conflicting literal checkout entries
- **THEN** the unit fails before ebuild write, Manifest, or smoke

#### Scenario: Identical rows do not create checkout ambiguity

- **WHEN** a literal has only distinct keys or identical repeated entries
- **THEN** the unit passes literal validation

### Requirement: Preserve verified pdfcraft Windows-only git pins

Both checks SHALL exempt only the verified `app-text/pdfcraft` `winprint` revision pairs from `https://github.com/storytold/winprint.rs` used by 0.21.1 and 0.22.0. The guard SHALL preserve those literal entries.

#### Scenario: Only the verified pair repeats

- **WHEN** pdfcraft 0.21.1 is checked and `winprint` is its sole duplicate
- **THEN** the guard allows the unit to proceed

#### Scenario: Other conflicts accompany the verified pair

- **WHEN** pdfcraft 0.22.0 is rejected
- **THEN** the reason names all 13 blocking crates and identifies `winprint` and its revisions as exempt

### Requirement: Report GitTag checkout conflicts per package

A conflict rejection SHALL name the package and target PV, affected crates and revisions, and the one-checkout-per-name limitation of `GIT_CRATES`. The known craft failure diagnostic SHALL reference the Storytold multi-revision git pins bug pack. Rejected units SHALL produce no held entry and SHALL follow normal per-package hard-failure handling.

#### Scenario: A selected conflict recurs

- **WHEN** a release with conflicting checkouts is selected for work again
- **THEN** update reports the rejection again
- **AND** unrelated packages can continue under normal scheduling

