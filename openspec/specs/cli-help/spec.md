# cli-help Specification

## Purpose

Define how the CLI exposes usage/help text via `--help` / `-h` (top-level and per-command), including bare-invocation behaviour. Help is flag-only; there is no `help` subcommand.

## Requirements

### Requirement: Help flag renders usage text

The CLI SHALL render its top-level usage/help text when invoked with the `--help` flag (or its `-h` short form), writing to standard output and exiting with status `0`. Top-level help SHALL present a brief catalog: global options and one-line descriptions of available work commands. Detailed argument and behaviour text for a single command SHALL appear on that command’s `--help`, not as a wall of detail at top level.

#### Scenario: User requests help via flag

- **WHEN** the user runs the program with `--help`
- **THEN** the program writes the top-level usage text to standard output
- **AND** the program exits with status `0`

#### Scenario: User requests help via short flag

- **WHEN** the user runs the program with `-h`
- **THEN** the program writes the top-level usage text to standard output
- **AND** the program exits with status `0`

### Requirement: Bare invocation shows top-level help and fails

When the program is invoked with no subcommand (empty command position after global options), the program SHALL write the same top-level usage/help text that `--help` produces to standard output (or the library’s equivalent full top-level help rendering) and SHALL exit with status `1`. Explicit top-level `--help` / `-h` remain the success path (exit `0`).

#### Scenario: Bare program prints full top-level help

- **WHEN** the user runs the program with no subcommand
- **THEN** the program writes top-level usage text that includes available commands and global options
- **AND** the program exits with status `1`

#### Scenario: Explicit help still succeeds

- **WHEN** the user runs the program with `--help`
- **THEN** the program writes top-level usage text
- **AND** the program exits with status `0`

### Requirement: Update help acknowledges cargo operator tools when documented

When operator-facing documentation or command-scoped update help lists conditional language/runtime tools for `DepsAndAssets`, it SHALL include `pycargoebuild` (and a crates.io fetcher such as `wget` or `aria2c`) among tools that may be required for cargo packages, consistent with README accuracy requirements in `project-docs`.

#### Scenario: README or update help names pycargoebuild

- **WHEN** an operator reads the documented runtime tools for `update`
- **THEN** `pycargoebuild` is named as a conditional requirement for cargo `DepsAndAssets` packages

### Requirement: Per-command help is detailed and flag-only

Each work subcommand (`list`, `outdated`, `update`, `rebuild`, `gencache`, `smoke`, `eclean`, `github-token`) SHALL support `--help` and `-h` that render command-scoped usage (that command’s arguments and local options when any exist), a brief description of the command’s behaviour, and a note that global options are supplied before the subcommand and are documented by top-level `--help`. Per-command help SHALL NOT be provided via a positional `help` subcommand.

#### Scenario: Update help documents package targets

- **WHEN** the user runs `update --help`
- **THEN** the usage text describes optional `PACKAGE...` targets (`category/package` or unambiguous package name)
- **AND** the usage text states that omitting targets updates packages that need work
- **AND** the program exits with status `0` without loading configuration

#### Scenario: List help is command-scoped

- **WHEN** the user runs `list --help`
- **THEN** the usage text describes the `list` command
- **AND** the program exits with status `0` without loading configuration

#### Scenario: Outdated help documents package targets

- **WHEN** the user runs `outdated --help`
- **THEN** the usage text describes optional `PACKAGE...` targets (`category/package` or unambiguous package name)
- **AND** the usage text states that omitting targets checks all discovered packages
- **AND** the program exits with status `0` without loading configuration

#### Scenario: Gencache help is command-scoped

- **WHEN** the user runs `gencache --help`
- **THEN** the usage text describes optional `PACKAGE...` targets and the `--force` option
- **AND** the usage text states that omitting targets regenerates cache for all packages
- **AND** the program exits with status `0` without loading configuration

#### Scenario: Smoke help is command-scoped

- **WHEN** the user runs `smoke --help`
- **THEN** the usage text describes optional `PACKAGE...` targets (`category/package` or unambiguous package name)
- **AND** the program exits with status `0` without loading configuration

#### Scenario: Command help points at global options

- **WHEN** the user runs any of `list --help`, `outdated --help`, `update --help`, `gencache --help`, `smoke --help`, `eclean --help`, or `github-token --help`
- **THEN** the help text indicates that global options go before the subcommand
- **AND** the help text directs the user to top-level `--help` for global options

### Requirement: Program name in help is mndz-overlay-manager

User-facing top-level help header and program description text SHALL use the name `mndz-overlay-manager` and SHALL NOT use the abbreviated form `mndz-overlay-mgr`.

#### Scenario: Top-level help uses canonical name

- **WHEN** the user runs the program with `--help`
- **THEN** the help text includes `mndz-overlay-manager`
- **AND** the help text does not present the program as `mndz-overlay-mgr`

### Requirement: Help does not list a help subcommand

Top-level usage/help text SHALL list the work subcommands `list`, `outdated`, `update`, `rebuild`, `gencache`, `eclean`, and `github-token` and SHALL NOT list a `help` subcommand.

#### Scenario: Available commands omit help

- **WHEN** the user runs the program with `--help`
- **THEN** the usage text includes `list`, `outdated`, `update`, `rebuild`, `gencache`, `eclean`, and `github-token`
- **AND** the usage text does not list `help` as an available command

### Requirement: Help enumerates github-token subcommand

The top-level usage/help text SHALL list the `github-token` subcommand among available work commands with a one-line description that it stores an encrypted GitHub token in the overlay-manager configuration.

#### Scenario: Help mentions github-token

- **WHEN** the user runs the program with `--help`
- **THEN** the usage text includes the `github-token` subcommand

### Requirement: github-token help is command-scoped

The `github-token` subcommand SHALL support `--help` and `-h` that describe interactive token and wrap-password prompts, `--force` to replace an existing `github-token` key, that a fine-grained PAT scoped to the assets repository with Contents: write is required, and that global options are supplied before the subcommand. The help SHALL NOT be provided via a positional `help` subcommand. Help SHALL exit with status `0` without loading configuration.

#### Scenario: github-token help succeeds

- **WHEN** the user runs `github-token --help`
- **THEN** the usage text describes interactive prompts and `--force`
- **AND** the program exits with status `0` without loading configuration

### Requirement: Top-level help catalogs eclean and distfiles-path

Top-level usage/help SHALL list `eclean` among work commands with a one-line description that it cleans the manager distfiles cache. Top-level help SHALL document the global option `--distfiles-path` (or equivalent long option name used by the parser) for overriding the manager distfiles directory.

#### Scenario: Top-level help names eclean

- **WHEN** the user runs the program with `--help`
- **THEN** the top-level usage text lists `eclean` among available work commands

#### Scenario: Top-level help names distfiles-path option

- **WHEN** the user runs the program with `--help`
- **THEN** the top-level usage text documents `--distfiles-path`

### Requirement: eclean help describes manager cache only

The `eclean` subcommand SHALL support `--help` / `-h` that describe deleting the manager private distfiles cache (default under XDG cache `mndz/overlay-manager/distfiles`), note that system Portage distfiles are not cleaned, and note that global options such as `--distfiles-path` are supplied before the subcommand.

#### Scenario: eclean help succeeds

- **WHEN** the user runs `eclean --help`
- **THEN** the usage text describes cleaning the manager distfiles cache
- **AND** the program exits with status `0` without requiring a valid overlay

### Requirement: Help enumerates gencache subcommand

The top-level usage/help text SHALL list the `gencache` subcommand among available commands so users can discover md5-cache generation alongside `list`, `outdated`, and `update`.

#### Scenario: Help mentions gencache

- **WHEN** the user runs the program with `--help`
- **THEN** the usage text includes the `gencache` subcommand

### Requirement: Help enumerates outdated subcommand

The top-level usage/help text SHALL list the `outdated` subcommand among available commands so users can discover update checking alongside `list` and `update`.

#### Scenario: Help mentions outdated

- **WHEN** the user runs the program with `--help`
- **THEN** the usage text includes the `outdated` subcommand

### Requirement: Help enumerates update subcommand

The top-level usage/help text SHALL list the `update` subcommand among available commands so users can discover package upgrading alongside `list` and `outdated`.

#### Scenario: Help mentions update

- **WHEN** the user runs the program with `--help`
- **THEN** the usage text includes the `update` subcommand

### Requirement: Help documents progress and color flags

The top-level usage/help text SHALL document the global options `--no-progress` and `--no-color`.

#### Scenario: Help mentions no-progress

- **WHEN** the user runs the program with `--help`
- **THEN** the usage text includes `--no-progress`

#### Scenario: Help mentions no-color

- **WHEN** the user runs the program with `--help`
- **THEN** the usage text includes `--no-color`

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

### Requirement: Outdated and update help document refresh and check cache

Per-command help for `outdated` and `update` SHALL document the `--refresh` flag as forcing a live outdated check or plan that ignores the check cache for reads. Command-scoped help or footers SHALL NOT claim that `outdated` has no subcommand-local flags when `--refresh` exists. Help text MAY briefly note that successful checks are cached for a configurable TTL to reduce repeated network work.

#### Scenario: Outdated help mentions refresh

- **WHEN** the user runs `outdated --help`
- **THEN** the usage text describes `--refresh`
- **AND** the program exits with status `0` without loading configuration

#### Scenario: Update help mentions refresh

- **WHEN** the user runs `update --help`
- **THEN** the usage text describes `--refresh`
- **AND** the program exits with status `0` without loading configuration

### Requirement: Selecting-command help documents exclude

Command-scoped help for `outdated`, `update`, `gencache`, and `smoke` SHALL document `--exclude` as a repeatable whitespace-separated list of package tokens in the same form as `PACKAGE`, and explain that a list containing spaces must be quoted as one shell argument. The help SHALL state that those tokens are removed from the positional selection, or from the whole inventory when no positionals are given, and that an empty selection is an error. That help SHALL exit with status `0` without loading configuration.

#### Scenario: Outdated help names exclude

- **WHEN** the user runs `outdated --help`
- **THEN** the usage text documents `--exclude` as a whitespace-separated, repeatable package list and explains quoting
- **AND** the program exits with status `0` without loading configuration

#### Scenario: Update help names exclude

- **WHEN** the user runs `update --help`
- **THEN** the usage text documents `--exclude`
- **AND** the program exits with status `0` without loading configuration

#### Scenario: Gencache help names exclude

- **WHEN** the user runs `gencache --help`
- **THEN** the usage text documents `--exclude` and still documents `--force`
- **AND** the program exits with status `0` without loading configuration

#### Scenario: Smoke help names exclude

- **WHEN** the user runs `smoke --help`
- **THEN** the usage text documents `--exclude` as a whitespace-separated, repeatable package list and explains quoting
- **AND** the program exits with status `0` without loading configuration

### Requirement: Exclude is not documented as a global

Top-level help SHALL NOT document `--exclude` as a global option. Help for `list`, `eclean`, and `github-token` SHALL NOT document `--exclude` as an option of those commands.

#### Scenario: Top-level help keeps exclude off the globals

- **WHEN** the user runs the program with `--help`
- **THEN** the usage text does not document `--exclude` as a global option

#### Scenario: List help omits exclude

- **WHEN** the user runs `list --help`
- **THEN** the usage text does not document `--exclude` as a `list` option

### Requirement: Help documents the no-metrics flag

The top-level usage/help text SHALL document the global option `--no-metrics`, stating that it turns off run metrics recording for that invocation and that work commands otherwise require GNU `/usr/bin/time`.

#### Scenario: Help mentions no-metrics

- **WHEN** the user runs the program with `--help`
- **THEN** the usage text includes `--no-metrics`

### Requirement: Help enumerates smoke subcommand

The top-level usage/help text SHALL list the `smoke` subcommand among available commands, with a one-line description saying it installs and checks overlay packages in a clean container.

#### Scenario: Help mentions smoke

- **WHEN** the user runs the program with `--help`
- **THEN** the usage text includes the `smoke` subcommand

### Requirement: Smoke help describes what a run does

`smoke --help` SHALL state that every on-disk version of each selected package is installed in a fresh Docker container and checked, that versions and lanes within a package run sequentially, that `--jobs` bounds concurrent packages and `--make-jobs` sets build parallelism, and that the command needs Docker with the containerd image store. It SHALL NOT document `--refresh`.

#### Scenario: Smoke help content

- **WHEN** the user runs `smoke --help`
- **THEN** the usage text describes optional `PACKAGE...` targets and states that omitting targets tests all discovered packages
- **AND** the text mentions `--jobs` for packages and `--make-jobs` for builds
- **AND** the text does not mention `--refresh`
- **AND** the program exits with status `0` without loading configuration

### Requirement: Smoke help documents the compile cache flags

`smoke --help` SHALL document `--no-compile-cache` as running without the per-package compile cache and `--reset-compile-cache` as deleting the selected packages' compile caches before their runs.

#### Scenario: Compile cache flags in help

- **WHEN** the user runs `smoke --help`
- **THEN** the usage text documents `--no-compile-cache` and `--reset-compile-cache`

### Requirement: Update help describes gated publishing

`update --help` SHALL state that every update is smoke-tested in both smoke types, native and prefix, before anything is published or committed. It SHALL state that successful updates are committed and the overlay is pushed. It SHALL document `--no-compile-cache` as running the gate's smoke runs without the per-package compile cache.

#### Scenario: Gate and push in help

- **WHEN** the user runs `update --help`
- **THEN** the usage text mentions the smoke test before publishing and the overlay push
- **AND** it documents `--no-compile-cache`

#### Scenario: Both types named

- **WHEN** the user runs `update --help`
- **THEN** the usage text states that updates are smoke-tested in both the native and prefix types

### Requirement: Help documents priority options

Top-level help SHALL document `--nice`, `--ionice-class` and `--ionice-level` with their valid values. It SHALL state that values are absolute, that the manager never raises its inherited priority, that container workloads follow the manager's priority, and that I/O priority depends on the disk's I/O scheduler.

#### Scenario: Help mentions priority options

- **WHEN** the user runs the program with `--help`
- **THEN** the usage text includes `--nice`, `--ionice-class` and `--ionice-level`
- **AND** the text notes that I/O priority depends on the I/O scheduler

### Requirement: Smoke help documents smoke types

`smoke --help` SHALL document `--type` with its values `native`, `prefix`, and `all` and its default `all`. It SHALL describe the native type as a current Gentoo stage3 container and the prefix type as a Gentoo Prefix on CentOS 7. It SHALL state that the first prefix image build can take several hours, and document `--reset-prefix-image` as forcing a fresh prefix bootstrap.

#### Scenario: Type help

- **WHEN** the user runs `smoke --help`
- **THEN** the usage text documents `--type native|prefix|all` with default `all` and documents `--reset-prefix-image`
- **AND** the program exits with status `0` without loading configuration

### Requirement: Help explains rebuild

`rebuild --help` SHALL state that the command needs at least one package, that it rebuilds the versions already in the overlay as new revisions with newly built assets, that running it accepts a moved upstream tag, and that it never deletes a release. It SHALL document `--no-compile-cache`.

#### Scenario: Rebuild help

- **WHEN** the user runs `rebuild --help`
- **THEN** the text covers these points and exits with status `0`
