# Spec Delta

## MODIFIED Requirements

### Requirement: Collect ebuilds via structural category heuristic

The library SHALL provide a discovery function that, given a validated overlay root path, walks the tree and returns all ebuilds found under category/package directories. A top-level directory SHALL be treated as a category if and only if it has at least one immediate child directory that contains one or more files ending in `.ebuild`, or that is unreadable. Names that start with a dot, and `eclass`, `licenses`, `metadata` and `profiles`, SHALL never be categories.

#### Scenario: Non-category top-level directories are skipped

- **WHEN** the overlay root contains `profiles/`, `metadata/`, and `dev-lang/haskell/haskell-9.4.5.ebuild`
- **THEN** discovery yields only the ebuild under `dev-lang`
- **AND** no entries are produced from `profiles` or `metadata`

#### Scenario: Category with multiple package versions

- **WHEN** a package directory contains `haskell-9.4.5.ebuild` and `haskell-9.6.1.ebuild`
- **THEN** discovery returns two ebuilds for that package with the respective versions

#### Scenario: Only package of a category is unreadable

- **WHEN** `dev-lang` contains only the directory `haskell`, and `haskell` cannot be listed
- **THEN** `dev-lang` is a category, and discovery reports `dev-lang/haskell` as unreadable

## ADDED Requirements

### Requirement: Unreadable directories are reported

A directory is unreadable when it cannot be listed or entered, or when its name is listed but cannot be examined, as with a broken link or a link loop. Discovery SHALL return each package whose directory is unreadable, with its path and the reason, beside the ebuilds of the other packages. Discovery SHALL fail with an error that names the path when the overlay root or a top-level directory that may be a category is unreadable. Names that start with a dot SHALL be ignored.

#### Scenario: Package directory that cannot be listed

- **WHEN** `dev-lang/haskell` has no permissions and `dev-lang/ghc` is readable
- **THEN** discovery returns the ebuilds of `dev-lang/ghc`, and `dev-lang/haskell` as unreadable

#### Scenario: Package directory that cannot be entered

- **WHEN** `dev-lang/haskell` has mode `644`
- **THEN** discovery reports `dev-lang/haskell` as unreadable

#### Scenario: Broken link in place of a package directory

- **WHEN** `dev-lang/haskell` is a link to a directory that does not exist, or a link to itself
- **THEN** discovery reports `dev-lang/haskell` as unreadable

#### Scenario: Link to a readable directory

- **WHEN** `dev-lang/haskell` is a link to a readable directory with ebuilds
- **THEN** discovery returns its ebuilds

#### Scenario: Unreadable category

- **WHEN** `dev-lang` has no permissions, has mode `644`, or is a broken link
- **THEN** discovery fails with an error that names `dev-lang`

#### Scenario: Files and names with a dot

- **WHEN** a category contains the plain file `metadata.xml` and the broken link `.#metadata.xml`
- **THEN** discovery ignores both

#### Scenario: Entry removed while the overlay is read

- **WHEN** a name has been listed and nothing exists under it any more when it is examined
- **THEN** discovery treats it as absent
