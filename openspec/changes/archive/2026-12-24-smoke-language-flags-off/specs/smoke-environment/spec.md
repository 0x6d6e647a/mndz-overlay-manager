# Spec Delta

## ADDED Requirements

### Requirement: Languages-off runs disable every language flag

A run with languages off SHALL disable every `l10n_*` flag of the package under test through a `package.use` line that names only that package. It SHALL NOT change the language flags of any other package. All other USE settings SHALL be those of the same run with all languages.

#### Scenario: Flags that default to on

- **WHEN** `media-gfx/photocraft` is built with languages off and its 36 language flags default to on
- **THEN** Portage builds it with none of them enabled

#### Scenario: Dependencies are unaffected

- **WHEN** a dependency of the package under test has `l10n_*` flags
- **THEN** its flags are the same as in a run with all languages

## MODIFIED Requirements

### Requirement: Stable system with the overlay accepted

Each container SHALL use the image's stable keyword default and SHALL additionally accept testing keywords for every package from the `mndz` repository. It SHALL accept every license. Testing keywords for other Gentoo packages SHALL be accepted only as specified for the runtime cap, the Python slot, and a package's smoke definition. USE settings beyond the profile's SHALL come only from a package's smoke definition and from a languages-off run.

#### Scenario: Overlay dependency is installable

- **WHEN** the package under test depends on another overlay package that is `~amd64` only
- **THEN** the dependency resolves without further configuration

#### Scenario: Unlisted testing dependency fails

- **WHEN** the package under test requires a Gentoo package that is `~amd64` only, and nothing accepts it
- **THEN** the run fails in the dependencies step
