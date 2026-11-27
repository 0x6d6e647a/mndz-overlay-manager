# Update apply spec delta

## MODIFIED Requirements

### Requirement: Preserve Autolith template body on Sbcl apply

When applying a `DepsAndAssets Sbcl` update, the program SHALL preserve the donor template body outside the rewritten assets parameters, SBCL atom, KEYWORDS, and PV filename. Parameterizing the deps assets URL with `${PV}` SHALL preserve non-assets `SRC_URI` companions and `FILESDIR` and `PATCHES` references.

#### Scenario: Template survives PV bump

- **WHEN** apply updates autolith from `0.17.2` to `0.18.0` using the seed ebuild as donor
- **THEN** the new ebuild still contains the seed’s private layout, identity stamping, network-install disablement, core build steps, and `IUSE` and `RESTRICT` test gating
- **AND** the deps assets URL uses `${PV}` for `0.18.0`

#### Scenario: Repaired revision remains the donor for a later PV

- **WHEN** Sbcl apply rewrites a revised Autolith ebuild for a newer upstream PV
- **THEN** the candidate retains the tracked install selection, staged runtime validation, provenance logic, wrapper recovery configuration, and any references used to install the offline bootstrap stub or package helpers
- **AND** the existing version-dependent fields use the candidate PV
