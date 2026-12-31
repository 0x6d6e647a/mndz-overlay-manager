# Spec Delta

## MODIFIED Requirements

### Requirement: List subcommand prints package atoms

The CLI SHALL provide a `list` subcommand that, after successful config load, path resolution, overlay validation, and ebuild discovery, writes one package atom per line to standard output in the form `category/package-version`. It SHALL exit with status `0` when it could read every package directory.

#### Scenario: List ebuilds in a populated overlay

- **WHEN** the user runs the program with the `list` subcommand against a valid overlay containing ebuilds
- **THEN** the program writes each discovered ebuild as a single line `category/package-version` to standard output
- **AND** the program exits with status `0`

#### Scenario: List uses ebuild atom formatting

- **WHEN** an ebuild is discovered at `dev-lang/haskell/haskell-9.4.5.ebuild`
- **THEN** the corresponding output line is exactly `dev-lang/haskell-9.4.5`

## ADDED Requirements

### Requirement: List names the packages it cannot read

When the directory of a package is unreadable, as `ebuild-discovery` defines it, `list` SHALL print the atoms of the other packages, log one error for each such package that names its directory and the reason, and exit with status `1`.

#### Scenario: One package directory cannot be listed

- **WHEN** the directory of `dev-util/opencode` cannot be listed and the user runs `list`
- **THEN** the atoms of all other packages are written to standard output
- **AND** one error names `dev-util/opencode` and its directory, and the exit status is `1`

#### Scenario: Unreadable ebuild

- **WHEN** an ebuild has no read permission and its directory is readable
- **THEN** `list` prints its atom and exits with status `0`, because it does not read ebuilds
