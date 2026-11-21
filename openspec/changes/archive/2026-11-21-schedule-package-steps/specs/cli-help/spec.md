## MODIFIED Requirements

### Requirement: Help documents jobs flag

The top-level usage/help text SHALL document the global option flags `--jobs`, `--make-jobs`, and `--xz-threads` before the subcommand. Each command’s help SHALL describe only the applicable controls, their units and command-specific defaults.

#### Scenario: Help mentions jobs

- **WHEN** the user runs the program with `--help`
- **THEN** the usage text includes `--jobs`

### Requirement: Smoke help describes what a run does

`smoke --help` SHALL state that every on-disk version of each selected package is installed in a fresh Docker container and checked, that versions and lanes within a package run sequentially, that `--jobs` bounds concurrent packages and `--make-jobs` sets build parallelism, and that the command needs Docker with the containerd image store. It SHALL NOT document `--refresh`.

#### Scenario: Smoke help content

- **WHEN** the user runs `smoke --help`
- **THEN** the usage text describes optional `PACKAGE...` targets and states that omitting targets tests all discovered packages
- **AND** the text mentions `--jobs` for packages and `--make-jobs` for builds
- **AND** the text does not mention `--refresh`
- **AND** the program exits with status `0` without loading configuration
