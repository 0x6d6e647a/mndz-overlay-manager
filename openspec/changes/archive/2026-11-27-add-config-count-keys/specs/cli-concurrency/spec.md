## ADDED Requirements

### Requirement: Count config keys

The config file SHALL accept the optional top-level keys `jobs`, `net-jobs`, `make-jobs` and `xz-threads`. Each SHALL be a positive integer with the same meaning as the option of the same name. A value that is not a positive integer SHALL be a config error that names the key, reported by every command that loads the config.

#### Scenario: Config sets jobs

- **WHEN** the config contains `jobs = 1` and the operator runs `update` with no count options on a host with eight processors
- **THEN** at most one package executes at once
- **AND** make jobs and xz threads resolve to 8

#### Scenario: Zero rejected

- **WHEN** the config contains `net-jobs = 0`
- **THEN** loading the config fails with an error naming `net-jobs`

#### Scenario: Non-integer rejected

- **WHEN** the config contains `make-jobs = "four"`
- **THEN** loading the config fails with an error naming `make-jobs`

#### Scenario: Config value above the processor count

- **WHEN** a host reports eight processors and the config contains `xz-threads = 12`
- **THEN** `update` resolves xz threads to 12

### Requirement: Command line overrides config counts

Each count SHALL be taken from its command-line option when given, otherwise from its config key when set, otherwise from the command default. The sources SHALL be chosen per setting, so an option for one count does not discard the config value of another. A command-line option for a setting that does not apply to the command SHALL remain a usage error, reported before the config is loaded. A config key for a setting that does not apply to the command SHALL be ignored.

#### Scenario: Option wins over key

- **WHEN** the config contains `jobs = 4` and the operator runs `--jobs 2 update`
- **THEN** jobs resolve to 2

#### Scenario: Other keys survive an option

- **WHEN** the config contains `jobs = 4` and `xz-threads = 3` and the operator runs `--jobs 2 update`
- **THEN** jobs resolve to 2 and xz threads resolve to 3

#### Scenario: Inapplicable key ignored

- **WHEN** the config contains `xz-threads = 4` and the operator runs `outdated` or `smoke`
- **THEN** the command runs normally with no warning or error about `xz-threads`

#### Scenario: Inapplicable option still rejected

- **WHEN** the config contains `xz-threads = 4` and the operator runs `--xz-threads 2 smoke`
- **THEN** the CLI reports that `--xz-threads` does not apply to this command and starts no container

#### Scenario: Bad option beats bad key

- **WHEN** the config contains `jobs = 0` and the operator runs `--jobs 0 update`
- **THEN** the CLI reports that `--jobs` requires a positive integer before the config is loaded

## MODIFIED Requirements

### Requirement: Command defaults and independent tool counts

Resolve counts once, after the config is loaded. Let C be the detected processor count, at least one. Default jobs SHALL be min(2,C) for update, one for smoke and C for gencache. Default net jobs SHALL be C for outdated and update, independent of jobs. Each applicable omitted tool count SHALL be max(1,floor(C/jobs)), where jobs is the resolved jobs value from whichever source supplied it. Each explicit positive count, from an option or a config key, wins independently, including above C.

#### Scenario: Defaults and overrides

- **WHEN** a host reports eight processors
- **THEN** plain update resolves to 2/4/4 jobs/make jobs/xz threads with 8 net jobs, and `--jobs 1 --xz-threads 12 update` resolves to 1/8/12 with 8 net jobs

#### Scenario: Net jobs independent of jobs

- **WHEN** a host reports eight processors and the operator runs `--jobs 1 update`
- **THEN** net jobs resolve to 8 and make jobs and xz threads resolve to 8

#### Scenario: Explicit net jobs on outdated

- **WHEN** a host reports eight processors and the operator runs `--net-jobs 3 outdated`
- **THEN** net jobs resolve to 3, and plain `outdated` resolves to 8

#### Scenario: Tool counts follow config jobs

- **WHEN** a host reports eight processors, the config contains `jobs = 4`, and the operator runs `update` with no count options
- **THEN** jobs resolve to 4, make jobs and xz threads resolve to 2, and net jobs resolve to 8
