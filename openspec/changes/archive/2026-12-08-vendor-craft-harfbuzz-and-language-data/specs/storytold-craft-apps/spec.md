# Spec Delta

## MODIFIED Requirements

### Requirement: Shared font embed

A craft app whose tag contains `crates/fonts/build.rs` SHALL BDEPEND on `media-fonts/craft-fonts:=` and SHALL export `CRAFT_FONTS_DIR="${BROOT}/usr/share/craft-fonts"` and `CRAFT_FONTS_REQUIRED=1` during compile. An app without that build script SHALL NOT set `CRAFT_FONTS_DIR`.

#### Scenario: Font crate embeds the shared checkout

- **WHEN** a craft app tag contains `crates/fonts/build.rs`
- **THEN** `BDEPEND` includes `media-fonts/craft-fonts:=`
- **AND** compile exports `CRAFT_FONTS_DIR="${BROOT}/usr/share/craft-fonts"` and `CRAFT_FONTS_REQUIRED=1`

#### Scenario: Font checkout inside a Gentoo Prefix

- **WHEN** such an app is emerged in a Gentoo Prefix
- **THEN** compile reads the fonts that `media-fonts/craft-fonts` installed inside that prefix

#### Scenario: App without the font crate stays unset

- **WHEN** a craft app tag has no `crates/fonts/build.rs`
- **THEN** the ebuild does not set `CRAFT_FONTS_DIR`
