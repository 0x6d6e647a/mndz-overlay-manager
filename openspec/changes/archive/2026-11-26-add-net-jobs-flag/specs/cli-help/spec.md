## MODIFIED Requirements

### Requirement: Help documents jobs flag

The top-level usage/help text SHALL document the global option flags `--jobs`, `--net-jobs`, `--make-jobs`, and `--xz-threads` before the subcommand. Each command’s help SHALL describe only the applicable controls, their units and command-specific defaults.

#### Scenario: Help mentions jobs

- **WHEN** the user runs the program with `--help`
- **THEN** the usage text includes `--jobs`
- **AND** the usage text includes `--net-jobs`

## ADDED Requirements

### Requirement: Outdated and update help document net jobs

`outdated --help` SHALL state that `--net-jobs` limits concurrent package checks and that it defaults to the host processor count. `update --help` SHALL state that `--net-jobs` limits concurrent package planning and defaults to the host processor count, separately from `--jobs`, which limits package execution slots. `outdated --help` SHALL NOT mention `--jobs` as applicable to `outdated`.

#### Scenario: Outdated help mentions net jobs

- **WHEN** the user runs `outdated --help`
- **THEN** the usage text describes `--net-jobs` as the limit on concurrent checks
- **AND** the usage text does not describe `--jobs` as applying to `outdated`
- **AND** the program exits with status `0` without loading configuration

#### Scenario: Update help separates net jobs from jobs

- **WHEN** the user runs `update --help`
- **THEN** the usage text describes `--net-jobs` as the limit on concurrent planning
- **AND** the usage text describes `--jobs` as the limit on package execution slots
