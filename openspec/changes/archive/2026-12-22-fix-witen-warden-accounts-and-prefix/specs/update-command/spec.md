# Spec Delta

## MODIFIED Requirements

### Requirement: Soft skips do not abort siblings

Packages that are unmapped, configured as unsupported, or not outdated SHALL be soft-skipped with a warning (or informational log), and other packages SHALL continue. Account packages (category `acct-user` or `acct-group`) are not unmapped packages. Soft skips alone SHALL NOT cause a non-zero exit status.

#### Scenario: Unsupported package is skipped

- **WHEN** a package is outdated but its technique is unsupported
- **THEN** the program logs a warning naming the package and continues with remaining packages

#### Scenario: Unmapped package is skipped

- **WHEN** a package outside the account categories has no hardcoded policy entry
- **THEN** the program logs a warning that no hardcoded policy exists for that package and continues

## ADDED Requirements

### Requirement: Account packages are left out of update silently

`update` SHALL NOT plan, change, or commit a package in category `acct-user` or `acct-group`, and SHALL NOT log a warning for leaving it out. Target resolution SHALL accept such a package like any other.

#### Scenario: Whole overlay

- **WHEN** the operator runs `update` without targets and the overlay contains `acct-user/witen-warden`
- **THEN** no output names `acct-user/witen-warden` and its ebuild is unchanged

#### Scenario: Only account packages selected

- **WHEN** the operator runs `update acct-user/witen-warden` and the spine succeeds
- **THEN** nothing is written to stdout and the exit status is `0`
