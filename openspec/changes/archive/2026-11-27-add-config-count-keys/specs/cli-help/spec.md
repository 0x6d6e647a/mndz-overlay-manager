## MODIFIED Requirements

### Requirement: Help documents jobs flag

The top-level usage/help text SHALL document the global option flags `--jobs`, `--net-jobs`, `--make-jobs`, and `--xz-threads` before the subcommand, and SHALL state that each also has a config key of the same name which the option overrides. Each command’s help SHALL describe only the applicable controls, their units and command-specific defaults.

#### Scenario: Help mentions jobs

- **WHEN** the user runs the program with `--help`
- **THEN** the usage text includes `--jobs`
- **AND** the usage text includes `--net-jobs`

#### Scenario: Help mentions config keys

- **WHEN** the user runs the program with `--help`
- **THEN** the usage text states that `--jobs`, `--net-jobs`, `--make-jobs` and `--xz-threads` each have a same-named config key
- **AND** the program exits with status `0` without loading configuration
