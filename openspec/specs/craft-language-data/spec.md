# craft-language-data Specification

## Purpose

Supplies Storytold craft apps with the translations and proofing data their releases pin, and lets users choose the compiled-in interface languages with Gentoo's `L10N` setting.

## Requirements

### Requirement: Pack the pinned language data

Full-path materialize of a Storytold craft app whose tag has a `craft-i18n.rev` SHALL pack files from `storytold/craft-i18n` at that commit under `cargo_home/craft-i18n/` in the crates tarball. It SHALL pack `locales/<locale>/<app>.tsv` for every locale that has one, the `common.tsv` of each of those locales, `language-data/`, `ATTRIBUTION.md`, and the repository's license files. It SHALL NOT pack another app's catalogs.

#### Scenario: WordCraft catalogs

- **WHEN** full-path materialize runs for wordcraft 0.20.2, whose `craft-i18n.rev` is `217f4130…`
- **THEN** the crates tarball contains `cargo_home/craft-i18n/locales/de/wordcraft.tsv` and `cargo_home/craft-i18n/locales/de/common.tsv` from that commit
- **AND** it contains `cargo_home/craft-i18n/language-data/en-us/spelling.dic`
- **AND** it contains no `pdfcraft.tsv`

#### Scenario: Locale without the app's catalog

- **WHEN** `craft-i18n` has `locales/fi/common.tsv` but no `locales/fi/wordcraft.tsv`
- **THEN** the wordcraft crates tarball has no `cargo_home/craft-i18n/locales/fi/`

#### Scenario: App without a pin

- **WHEN** full-path materialize runs for a craft app whose tag has no `craft-i18n.rev`
- **THEN** its crates tarball has no `cargo_home/craft-i18n/` directory

### Requirement: Fail when pinned language data is unusable

A craft app unit with a `craft-i18n.rev` SHALL hard-fail before Manifest, smoke, or publication when the pin is not a full commit, the commit cannot be fetched, no locale has the app's catalog, or `language-data/` is missing. The message SHALL begin with `craft language data failed:` and SHALL name the pin and the cause.

#### Scenario: No catalog for the app

- **WHEN** the pinned commit has no `locales/*/wordcraft.tsv`
- **THEN** the wordcraft unit fails with a message naming the pin and `wordcraft.tsv`
- **AND** no smoke container starts for that unit

#### Scenario: Pin cannot be fetched

- **WHEN** the fetch of the pinned commit fails
- **THEN** the unit fails with a message naming the pin and the fetch error

### Requirement: Map catalog locales to Gentoo language tags

Each packed catalog locale SHALL map to the Gentoo `L10N` tag with the same name, compared without case. `zh-hans` SHALL map to `zh-CN`. `zh-hant` SHALL map to both `zh-TW` and `zh-HK`. A locale with no tag in the managed Gentoo tree's `profiles/desc/l10n.desc` SHALL hard-fail the unit with a message that begins with `craft language data failed:` and names the locale.

#### Scenario: Regional tag

- **WHEN** an app has a `pt-br` catalog
- **THEN** its language list contains `pt-BR`

#### Scenario: Chinese catalogs

- **WHEN** an app has `zh-hans` and `zh-hant` catalogs
- **THEN** its language list contains `zh-CN`, `zh-HK` and `zh-TW`

#### Scenario: Unknown locale

- **WHEN** an app has a catalog for a locale that has no Gentoo tag and no mapping
- **THEN** the unit fails before Manifest, smoke, or publication with a message naming that locale

### Requirement: Write the language list and hook

A Cargo rewrite of a craft app whose crates tarball has language data SHALL write one sorted `CRAFT_LANGS="<tags>"` assignment before `inherit`, listing exactly the tags of the packed catalogs. Its `src_prepare` SHALL call `mndz-cargo_language_data` after `mndz-cargo_git_sources`. A rewrite whose tarball has none, for a version without a pin, SHALL write neither.

#### Scenario: Version adds languages

- **WHEN** the donor ebuild lists 36 catalogs' tags and the new version's tarball has two more catalogs
- **THEN** the new ebuild has one `CRAFT_LANGS` assignment that includes the two added languages

#### Scenario: First version with language data

- **WHEN** the donor ebuild has no `CRAFT_LANGS` and the new version's tarball has language data
- **THEN** the new ebuild assigns `CRAFT_LANGS` before `inherit`
- **AND** its `src_prepare` calls `default`, `mndz-cargo_git_sources` and `mndz-cargo_language_data` in that order

#### Scenario: Hand-written flags survive

- **WHEN** the donor's `IUSE` contains flags other than languages
- **THEN** the new ebuild's `IUSE` assignment is unchanged

#### Scenario: Pin removed upstream

- **WHEN** the donor has `CRAFT_LANGS` and the new version has no `craft-i18n.rev`
- **THEN** the new ebuild has neither `CRAFT_LANGS` nor a `mndz-cargo_language_data` call

### Requirement: Reuse requires pinned language data

Reuse of a craft app's crates release SHALL require `cargo_home/craft-i18n/` with the app's catalogs when that version's tag has a `craft-i18n.rev`. A release without them SHALL hard-fail the package before any mutation, with a message that names the release and says to remove it so the full path can republish it. A valid reuse SHALL take the language list from the tarball.

#### Scenario: Release packed before language data

- **WHEN** `update` would reuse the `pdfcraft-0.23.1` release, whose tarball has no language data although its tag has a `craft-i18n.rev`
- **THEN** pdfcraft hard-fails before ebuild, Manifest, or commit mutation
- **AND** the message names `pdfcraft-0.23.1` and tells the operator to remove that release

#### Scenario: Release with language data

- **WHEN** the reused tarball has the app's catalogs
- **THEN** the written ebuild's `CRAFT_LANGS` matches those catalogs
- **AND** `storytold/craft-i18n` is not fetched

#### Scenario: Present version is not a gap

- **WHEN** a committed craft ebuild has no `CRAFT_LANGS` and needs no other work
- **THEN** `outdated` and `update` do not report it as needing work for that reason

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

### Requirement: Build with the packed language data

`mndz-cargo_language_data` SHALL point the build at the packed data and SHALL make missing data a build error while at least one interface language is selected. With none selected, the build SHALL succeed with an English interface. The function SHALL die in `src_prepare` when the data is missing from the tarball or when its catalogs and `CRAFT_LANGS` disagree.

#### Scenario: English only

- **WHEN** wordcraft is emerged with `L10N="en"`
- **THEN** the build succeeds with an English interface and the embedded proofing data

#### Scenario: Tarball without language data

- **WHEN** an ebuild that calls the function unpacks a crates tarball with no `cargo_home/craft-i18n/`
- **THEN** `src_prepare` dies naming the missing directory

#### Scenario: Catalog not listed

- **WHEN** the tarball has a `de` catalog and `CRAFT_LANGS` does not list `de`
- **THEN** `src_prepare` dies naming `de`

### Requirement: Proofing data does not depend on L10N

An app that embeds proofing data SHALL embed upstream's default set, whatever `L10N` selects.

#### Scenario: French interface, German hyphenation

- **WHEN** wordcraft is emerged with `L10N="fr"`
- **THEN** its embedded proofing data includes English spelling and German hyphenation

### Requirement: Test builds keep every language

With `USE=test`, every packed interface language SHALL be compiled in, whatever `L10N` selects, and the build SHALL tell the user when this overrides a disabled language. Upstream's test suite requires the complete set.

#### Scenario: Tests with one language selected

- **WHEN** wordcraft is emerged with `USE="test"` and `L10N="de"`
- **THEN** every packed language is compiled in
- **AND** the build output says that test builds include all languages

### Requirement: Licenses of embedded proofing data

The wordcraft ebuild SHALL declare the licenses of its embedded proofing data in the `LICENSE+=` that follows the generated crate-license block, including `SCOWL` and `Ispell`.

#### Scenario: Dictionary licenses are declared

- **WHEN** a wordcraft ebuild with language data is inspected
- **THEN** its `LICENSE` includes `SCOWL`, `Ispell`, `BSD`, `MIT`, `public-domain` and `CC0-1.0`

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
