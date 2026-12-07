# Spec Delta

## ADDED Requirements

### Requirement: Smoke type selection

`smoke` SHALL accept `--type native`, `--type prefix`, or `--type all`, defaulting to `all`. `native` runs only in the native smoke image, `prefix` only in the prefix smoke image (see `smoke-prefix-image`), and `all` in both. Any other value SHALL fail option parsing with exit status `1` before configuration is loaded. Only the images of selected types SHALL be built or used.

#### Scenario: Default is all

- **WHEN** the operator runs `smoke crush`
- **THEN** `dev-util/crush` has native runs and prefix runs

#### Scenario: Native only

- **WHEN** the operator runs `smoke --type native crush`
- **THEN** only native runs are performed and the prefix image is neither built nor used

#### Scenario: Invalid type

- **WHEN** the operator runs `smoke --type chroot`
- **THEN** option parsing fails with exit status `1`

### Requirement: Every planned run is repeated per selected type

Run planning (versions, lanes, ceilings, keyword skips, and planning failures) SHALL be the same for each smoke type. Each planned run, skip, or planning failure SHALL produce one result per selected type. A run of one type failing SHALL NOT prevent the run of the other type.

#### Scenario: Two lanes, two types

- **WHEN** `dev-util/beads-1.3.4` serves two distinct ceilings and `--type all` is given
- **THEN** it has four runs: native and prefix for each ceiling

#### Scenario: Native failure in standalone smoke

- **WHEN** the native run of an ebuild fails and `--type all` is given
- **THEN** the prefix run of that ebuild and lane is still performed

### Requirement: Prefix type needs a supported architecture

When the prefix type is selected and the host architecture is not supported by `smoke-prefix-image`, `smoke` SHALL exit with status `1` before any run, naming the architecture. It SHALL NOT fall back to native only.

#### Scenario: All on an unsupported architecture

- **WHEN** the host architecture has no CentOS 7 image and the operator runs `smoke`
- **THEN** `smoke` exits with status `1` naming the architecture and performs no run

### Requirement: Resetting the prefix image

With `--reset-prefix-image`, `smoke` SHALL rebuild the prefix bootstrap before its first prefix run, as specified by `smoke-prefix-image`. With `--type native`, the flag SHALL fail option validation with exit status `1`.

#### Scenario: Reset with native only

- **WHEN** the operator runs `smoke --type native --reset-prefix-image`
- **THEN** the program exits with status `1` before any image work

## MODIFIED Requirements

### Requirement: One result line per run on stdout

When a run finishes, or an ebuild is skipped or failed without a container, `smoke` SHALL write exactly one line to standard output: the ebuild atom `category/package-PVR`, the smoke type label `[native]` or `[prefix]`, the lane label in parentheses when the run has one, a colon, and the outcome. The outcome SHALL be `pass`, `skip: <reason>`, or `fail: <stage>`, where the stage is `plan`, `dependencies`, `build`, or `check` followed by the names of the failed checks. Lines SHALL appear in run order.

#### Scenario: Pass line with a lane

- **WHEN** the tilde-lane native run of `dev-util/beads-1.3.4` passes on amd64
- **THEN** stdout contains `dev-util/beads-1.3.4 [native] (dev-lang/go ~amd64): pass`

#### Scenario: Failed checks are named

- **WHEN** the prefix run of `dev-lisp/qlot-1.8.4` installs and its check named `version` fails
- **THEN** stdout contains `dev-lisp/qlot-1.8.4 [prefix]: fail: check version`

#### Scenario: Build failure

- **WHEN** the package step of a run fails
- **THEN** that run's line ends with `fail: build`

#### Scenario: Label with a single type

- **WHEN** the operator runs `smoke --type native deno-bin` and the run passes
- **THEN** stdout contains `dev-lang/deno-bin-<PVR> [native]: pass`

### Requirement: Smoke subcommand-local flags

`smoke` SHALL accept the subcommand-local flags `--exclude` (see `package-exclude`), `--no-compile-cache` and `--reset-compile-cache` (see `smoke-compile-cache`), `--type`, and `--reset-prefix-image`.

#### Scenario: Compile cache flags with a target

- **WHEN** the operator runs `smoke --no-compile-cache --reset-compile-cache crush`
- **THEN** option parsing succeeds and only `dev-util/crush` is selected

#### Scenario: Type and reset with a target

- **WHEN** the operator runs `smoke --type prefix --reset-prefix-image crush`
- **THEN** option parsing succeeds and only `dev-util/crush` is selected

### Requirement: Stable order within each package

Smoke SHALL run up to the resolved jobs count of distinct packages concurrently. Within each package all PVs and lanes run sequentially in ascending version order and plain before tilde, and for each version and lane the native run precedes the prefix run. With one slot preserve package-key order. Each emerge runs one package job.

#### Scenario: Only one selected package

- **WHEN** four slots are available for one package with two versions and multiple lanes
- **THEN** at most one of its runs executes at any time

#### Scenario: Native before prefix

- **WHEN** `smoke crush` runs with `--type all`
- **THEN** each `dev-util/crush` native run finishes before the prefix run of the same version and lane starts
