# Spec Delta

## MODIFIED Requirements

### Requirement: Unconfigured when absent from policy map

When a package other than an account package (category `acct-user` or `acct-group`) has no hardcoded policy (or no source), the outdated check SHALL treat it as unconfigured and log a warning, continuing with other packages, matching the existing soft-warning behavior for unconfigured packages.

#### Scenario: Package missing from map

- **WHEN** a discovered package outside the account categories is not present in the hardcoded policy map
- **THEN** the program logs a warning that no update source is configured for that package and does not print an outdated stdout line for it

## ADDED Requirements

### Requirement: Account packages are skipped silently by outdated

For a package in category `acct-user` or `acct-group`, `outdated` SHALL make no request, write no stdout line, and log no warning. The package SHALL still count as checked: its progress row finishes as unsupported and the exit status is unaffected.

#### Scenario: Whole overlay

- **WHEN** `outdated` checks every package and the overlay contains `acct-user/witen-warden`
- **THEN** it writes no line and no warning for `acct-user/witen-warden`

#### Scenario: Explicit target

- **WHEN** the operator runs `outdated acct-user/witen-warden`
- **THEN** stdout is empty, no warning is logged, and the exit status is `0`
