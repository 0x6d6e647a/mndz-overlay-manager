# Spec Delta

## MODIFIED Requirements

### Requirement: Per-package compile cache volume

Unless `--no-compile-cache` is given, each smoke run container SHALL mount the subdirectory `<category>/<package>` of its smoke type's compile cache volume, for the package under test, as its compile cache. The volume is `mndz-smoke-compile-cache` for native runs and `mndz-smoke-prefix-compile-cache` for prefix runs. The volumes SHALL persist across smoke commands. The container SHALL NOT see any other part of either volume.

#### Scenario: Cache persists across commands

- **WHEN** `smoke --type native crush` runs twice, in two separate commands
- **THEN** both runs mount the same `dev-util/crush` part of `mndz-smoke-compile-cache`

#### Scenario: Other packages are not visible

- **WHEN** a process in the run container for `dev-util/crush` lists or opens paths outside its compile cache directory
- **THEN** it cannot reach the cache of any other package

#### Scenario: Types do not share a cache

- **WHEN** `smoke crush` performs a native run and a prefix run
- **THEN** the native run mounts `dev-util/crush` of `mndz-smoke-compile-cache` and the prefix run mounts `dev-util/crush` of `mndz-smoke-prefix-compile-cache`

### Requirement: Compile cache cleanup at start

At the start of every `smoke` command that uses the compile cache, and of every `update` command that will run gated smoke runs with the compile cache, the program SHALL clean the compile cache volume of each smoke type it will run. Before the first run it SHALL remove, in order: caches of packages no longer in the overlay inventory; caches unused for 30 days; then the least recently used package caches, across both volumes, until their total fits the budget. In kept caches it SHALL delete Go and Zig entries unused for 30 days.

#### Scenario: Package removed from the overlay

- **WHEN** `dev-util/old` is no longer in the overlay and its cache exists
- **THEN** its cache is removed before the first run

#### Scenario: Over budget

- **WHEN** the caches of both volumes total 4 GiB and the budget is 3 GiB
- **THEN** whole package caches are removed, least recently used first, until the total is at most 3 GiB

#### Scenario: Update cleans before its first gate

- **WHEN** `update` will gate at least one unit with the compile cache
- **THEN** cleanup runs before that unit's first gated run

### Requirement: Resetting compile caches

With `--reset-compile-cache`, `smoke` SHALL delete the compile caches of every selected package, in the volumes of the selected smoke types, before the first run. Caches of packages that are not selected, and caches in the volume of a type that is not selected, SHALL be kept.

#### Scenario: Reset one package

- **WHEN** the operator runs `smoke --reset-compile-cache crush`
- **THEN** the `dev-util/crush` caches of both types are empty when its first runs start
- **AND** caches of other packages are unchanged

#### Scenario: Reset with no compile cache

- **WHEN** the operator runs `smoke --reset-compile-cache --no-compile-cache crush`
- **THEN** the `dev-util/crush` caches are deleted and the runs use no compile cache

#### Scenario: Reset one type

- **WHEN** the operator runs `smoke --type prefix --reset-compile-cache crush`
- **THEN** the `dev-util/crush` cache in `mndz-smoke-compile-cache` is unchanged

### Requirement: Running without a compile cache

With `--no-compile-cache` on `smoke` or `update`, smoke runs of every type SHALL NOT mount a compile cache volume and SHALL build with ccache and sccache disabled and with the Go, configure, and Zig caches left at Portage's per-build defaults. Cleanup SHALL NOT run.

#### Scenario: Opt-out run

- **WHEN** the operator runs `smoke --no-compile-cache crush`
- **THEN** no run container has a `mndz-smoke-compile-cache` or `mndz-smoke-prefix-compile-cache` mount
- **AND** the build performs no ccache lookups

#### Scenario: Update opt-out

- **WHEN** the operator runs `update --no-compile-cache crush`
- **THEN** the gated run containers have no compile cache mount and no cleanup runs

#### Scenario: Rust opt-out

- **WHEN** the operator runs `smoke --no-compile-cache hk`
- **THEN** its Rust compiles do not go through sccache
