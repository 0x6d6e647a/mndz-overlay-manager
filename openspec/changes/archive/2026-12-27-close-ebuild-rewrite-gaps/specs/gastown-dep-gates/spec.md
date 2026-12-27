# Spec Delta

## ADDED Requirements

### Requirement: Only Dolt dependency atoms change

When the program sets the Dolt floor, it SHALL change only atoms of exactly `dev-db/dolt`, and only in dependency variables, by the rules of `ebuild-assignments` for a runtime package. An atom that those rules refuse SHALL fail the Gas Town unit. When no dependency variable has a `dev-db/dolt` atom, the program SHALL hard-fail the unit before overlay mutation and SHALL NOT add one.

#### Scenario: Package whose name starts the same

- **WHEN** `RDEPEND` contains `dev-db/doltgres` and `>=dev-db/dolt-1.82.4`, and the tag's floor is `2.0.7`
- **THEN** the second atom becomes `>=dev-db/dolt-2.0.7` and `dev-db/doltgres` is unchanged

#### Scenario: Comment and message that name Dolt

- **WHEN** the ebuild has a comment and an error message that name `dev-db/dolt`, and its floor is raised
- **THEN** the comment and the message are unchanged

#### Scenario: Blocker on an old Dolt

- **WHEN** `RDEPEND` contains `!<dev-db/dolt-1.0` and `>=dev-db/dolt-1.82.4`
- **THEN** the Gas Town unit fails before overlay mutation with an error that names the ebuild, the line and `!<dev-db/dolt-1.0`

#### Scenario: Atom only in a comment

- **WHEN** `dev-db/dolt` appears in a comment of the ebuild and in no dependency variable
- **THEN** the Gas Town unit hard-fails before overlay mutation with an error that says the ebuild has no `dev-db/dolt` dependency
