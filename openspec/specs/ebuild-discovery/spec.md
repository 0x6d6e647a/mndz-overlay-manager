# ebuild-discovery Specification

## Purpose

Define the library inventory of ebuilds: types, atom formatting, tree walk, category heuristic, and fail-fast parse errors.

## Requirements

### Requirement: Ebuild type and atom formatting

The library SHALL provide an `Ebuild` value with category, package name, version, and filesystem path fields, and a pure function that formats an `Ebuild` as the atom string `category/package-version`.

#### Scenario: Atom from ebuild fields

- **WHEN** an `Ebuild` has category `app-editors`, package `vim`, and version `9.0.1234`
- **THEN** the atom formatting function returns `app-editors/vim-9.0.1234`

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

### Requirement: Malformed ebuild filenames fail discovery

If any file ending in `.ebuild` is found in a package directory and cannot be parsed as `package-version.ebuild` where the package portion matches the parent directory name, discovery SHALL fail with an error identifying the path.

#### Scenario: Ebuild name missing version

- **WHEN** a package directory contains a file such as `haskell.ebuild` that cannot be split into package and version
- **THEN** discovery returns an error naming that file path

#### Scenario: Package name mismatches parent directory

- **WHEN** a package directory named `haskell` contains `foo-1.0.ebuild`
- **THEN** discovery returns an error naming that file path

### Requirement: Non-ebuild files do not populate inventory

Files in package directories that do not end in `.ebuild` (for example `Manifest`, `metadata.xml`) SHALL be ignored for inventory purposes and SHALL NOT cause discovery to fail.

#### Scenario: Package directory with Manifest

- **WHEN** a package directory contains valid `*.ebuild` files and a `Manifest`
- **THEN** discovery returns only the ebuilds
- **AND** does not report an error for `Manifest`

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
