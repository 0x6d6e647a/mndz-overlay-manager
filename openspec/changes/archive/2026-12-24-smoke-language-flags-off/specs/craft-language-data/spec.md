# Spec Delta

## ADDED Requirements

### Requirement: Keep catalogs a build script reads

`mndz-cargo_language_data` SHALL keep a packed catalog whose flags are all disabled when a `build.rs` file in the app's source contains the path `locales/<locale>/` for that catalog. The build output SHALL name each catalog kept for this reason. Keeping one SHALL NOT count as selecting a language. When no build script contains such a path, the catalog SHALL be removed as usual.

#### Scenario: Build script checks one catalog

- **WHEN** cadcraft 0.22.1, whose build script reads `locales/zh-hans/cadcraft.tsv`, is emerged with `L10N="en"`
- **THEN** the build succeeds
- **AND** the build output says that the `zh-hans` catalog was kept

#### Scenario: Another language selected

- **WHEN** cadcraft 0.22.1 is emerged with `L10N="de"`
- **THEN** the `de` and `zh-hans` catalogs are kept, the other catalogs are removed, and the build succeeds

#### Scenario: Upstream drops the check

- **WHEN** a later cadcraft release has no fixed catalog path in its build scripts and is emerged with `L10N="en"`
- **THEN** no catalog is kept, with no change to the ebuild or the eclass

#### Scenario: App without a fixed path

- **WHEN** photocraft is emerged with `L10N="en"`
- **THEN** no catalog is kept and the interface is English only

## MODIFIED Requirements

### Requirement: Language USE flags

A craft app ebuild with `CRAFT_LANGS` SHALL offer one `l10n_<tag>` USE flag per listed tag, enabled by default. Interface languages whose flags are disabled SHALL NOT be compiled in from the packed data, except from a catalog kept because a build script reads it. Languages that an app compiles in from its own source are not affected by the flags. `zh-hant` SHALL be compiled in when either `l10n_zh-TW` or `l10n_zh-HK` is enabled. English SHALL always be available and SHALL have no flag.

#### Scenario: L10N is unset

- **WHEN** wordcraft is emerged on a system that does not set `L10N`
- **THEN** every listed interface language is compiled in

#### Scenario: One language selected

- **WHEN** wordcraft is emerged with `L10N="de"`
- **THEN** German and English are the only interface languages

#### Scenario: Hong Kong selects Traditional Chinese

- **WHEN** wordcraft is emerged with `L10N="zh-HK"`
- **THEN** the Traditional Chinese interface is compiled in and the Simplified Chinese interface is not

#### Scenario: App with its own translations

- **WHEN** cadcraft 0.22.1, which compiles its translations from its own source tree, is emerged with `L10N="en"`
- **THEN** its interface languages are the same as when `L10N` is unset
