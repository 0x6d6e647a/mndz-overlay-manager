# Spec Delta

## MODIFIED Requirements

### Requirement: Unreadable Gentoo runtime ebuilds are skipped with a warning

When an ebuild in the managed Gentoo tree cannot be opened, is not valid UTF-8, or has an assignment that ceiling discovery needs and cannot read, the program SHALL leave that ebuild out, whatever the locale. A run that reads it SHALL log one warning that names the file and, for an assignment, the line and the variable. The warning SHALL NOT change the exit status. An unreadable ebuild of a runtime package in the overlay SHALL fail the packages that need that runtime.

#### Scenario: Gentoo ebuild with joined parts

- **WHEN** one `dev-lang/python` ebuild in the Gentoo tree has `KEYWORDS="~amd64"${EXTRA}` and the others are readable
- **THEN** `outdated` logs one warning that names that file, its line and `KEYWORDS`
- **AND** the ceilings come from the other ebuilds

#### Scenario: Overlay runtime ebuild

- **WHEN** the `KEYWORDS` of a `dev-lang/bun-bin` ebuild in the overlay cannot be read
- **THEN** planning fails for the packages that use Bun, with an error that names the file

#### Scenario: Gentoo ebuild that is not UTF-8

- **WHEN** one `dev-lang/go` ebuild in the Gentoo tree contains the byte `0xFF` and the others are readable
- **THEN** `outdated` logs one warning that names that file and exits with the same status as without it
- **AND** the ceilings come from the other ebuilds

#### Scenario: Gentoo ebuild that cannot be opened

- **WHEN** one `dev-lang/go` ebuild in the Gentoo tree has no read permission and the others are readable
- **THEN** `outdated` logs one warning that names that file and the reason
- **AND** the ceilings come from the other ebuilds

#### Scenario: Package directory that cannot be listed

- **WHEN** the `dev-lang/go` directory of the Gentoo tree cannot be listed
- **THEN** planning fails for the packages that use Go, with an error that names the directory
- **AND** other selected packages continue
