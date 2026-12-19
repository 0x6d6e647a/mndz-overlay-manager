# Spec Delta

## ADDED Requirements

### Requirement: Go and Rust results are shared between smoke types

A package's Go build results and Rust compile results SHALL be kept once per package and used by its runs of both smoke types, so a result stored by a run of one type is reused by a later run of the other type when its inputs match. ccache, configure and Zig results SHALL stay private to each type.

#### Scenario: Prefix run after a native run

- **WHEN** `smoke usage` performs a native run and then a prefix run of `dev-util/usage` with the same Rust version
- **THEN** the prefix run's cacheable Rust compiles are sccache hits

#### Scenario: Native run reuses prefix results

- **WHEN** only a prefix run has built `dev-db/dolt-2.8.5` and a native run of the same version follows
- **THEN** the native run reuses the stored Go results whose inputs match

#### Scenario: C results stay per type

- **WHEN** a native run and a prefix run of one package compile the same C file
- **THEN** each run looks up and stores that compile only in its own type's ccache

### Requirement: Go results that compile C stay per type

Prefix builds SHALL add a marker definition to their C preprocessor flags, including the flags Go passes to C compilers, with and without the compile cache, so that Go results that compile C code are never shared between types. Go results whose inputs do not change with the marker SHALL still be shared.

#### Scenario: cgo package in both types

- **WHEN** `smoke dolt` performs a native run and then a prefix run
- **THEN** the prefix run builds its own results for Go packages that compile C and for packages that depend on them
- **AND** it reuses native's results for the other Go packages

#### Scenario: Eclass sets Go's C flags

- **WHEN** a Go ebuild's eclass sets the C flags Go uses from Portage's preprocessor flags during a prefix build
- **THEN** the flags Go passes to the C compiler still contain the marker

### Requirement: Prefix runs fall back to private Go and Rust results

When a prefix container cannot use the shared results, the command's prefix runs SHALL keep Go and Rust results in the prefix's private part of the package cache, and the command SHALL log one warning naming the cause. Run outcomes SHALL NOT change. Private Go and Rust results unused for 30 days SHALL be removed even while the package's cache stays in use.

#### Scenario: Shared results unavailable

- **WHEN** the host cannot give prefix containers the shared results during `smoke --type prefix dolt`
- **THEN** the command logs one warning that prefix runs use private Go and Rust results, with the cause
- **AND** its runs proceed with those private results

#### Scenario: Stale private results

- **WHEN** a package's private prefix Go results were last used 31 days ago and native runs used the package yesterday
- **THEN** cleanup removes the private prefix Go results and keeps the rest of the package's cache

### Requirement: Cleanup does not delete a cache in use

A reset or inventory removal SHALL NOT delete a package's cache while a run of another command holds it. A reset SHALL log that it is waiting, delete the cache when that run ends, and do so before its own command's first run of that package. An inventory removal of a held cache SHALL be left to a later cleanup. A waiting reset SHALL NOT stop other commands from cleaning or from running other packages.

#### Scenario: Reset during another command's run

- **WHEN** `update` is gating `dev-db/dolt` and the operator runs `smoke --type prefix --reset-compile-cache dolt`
- **THEN** the `smoke` command logs that it is waiting for the `dev-db/dolt` compile cache
- **AND** it deletes that cache after the gated run ends and before its own first run of `dev-db/dolt`

#### Scenario: Other commands continue

- **WHEN** a reset waits for the `dev-db/dolt` compile cache
- **THEN** a third command can still clean the compile cache and run `dev-util/usage`

### Requirement: Compile cache layout version

The compile cache volume SHALL record its layout version. The first cache-enabled command that finds the earlier layout, with one volume per smoke type, SHALL discard the volume's contents once, log that every package cache starts empty and that `mndz-smoke-prefix-compile-cache` is unused and can be removed, and then use the current layout. A command that finds a layout version it does not know SHALL warn and run without the compile cache, leaving the volume unchanged.

#### Scenario: First command after upgrading

- **WHEN** `smoke crush` finds `mndz-smoke-compile-cache` in the earlier layout
- **THEN** it logs that the compile cache was emptied for a new layout and names `mndz-smoke-prefix-compile-cache` as removable
- **AND** its runs start with empty caches in the current layout

#### Scenario: Unknown layout

- **WHEN** the volume records a layout version the program does not know
- **THEN** the command logs a warning and its runs use no compile cache
- **AND** the volume is unchanged

#### Scenario: Opt-out command

- **WHEN** `smoke --no-compile-cache crush` finds the earlier layout
- **THEN** the volume is not converted

## MODIFIED Requirements

### Requirement: Per-package compile cache volume

Unless `--no-compile-cache` is given, each smoke run container SHALL mount, for the package under test, parts of the subdirectory `<category>/<package>` of the volume `mndz-smoke-compile-cache` as its compile cache: the package's shared Go and Rust results and the private part of the run's smoke type. The volume SHALL persist across smoke commands. The container SHALL NOT see any other package's cache, the other type's private part, or cleanup's records.

#### Scenario: Cache persists across commands

- **WHEN** `smoke --type native crush` runs twice, in two separate commands
- **THEN** both runs mount the same `dev-util/crush` part of `mndz-smoke-compile-cache`

#### Scenario: Other packages are not visible

- **WHEN** a process in the run container for `dev-util/crush` lists or opens paths outside its compile cache directory
- **THEN** it cannot reach the cache of any other package

#### Scenario: Types do not share a cache

- **WHEN** `smoke crush` performs a native run and a prefix run
- **THEN** neither run can see or change the other type's ccache, configure or Zig results

#### Scenario: Types share Go and Rust results

- **WHEN** `smoke crush` performs a native run and a prefix run
- **THEN** both runs use the same `dev-util/crush` Go and Rust results in `mndz-smoke-compile-cache`

### Requirement: Compile cache directories are prepared before the run

Before creating a run container, `smoke` SHALL ensure the package's cache directories exist in the volume, with the shared part and the run type's private part writable by that type's builds, using a container that runs only the program's own commands. A run SHALL NOT fail because a cache directory did not exist yet, including after another command reset the package.

#### Scenario: First smoke of a package

- **WHEN** `smoke beads` runs and the volume has no `dev-util/beads` directory
- **THEN** the directory is created before the run container is created
- **AND** the build can write to it

#### Scenario: Reset by another command after preparation

- **WHEN** a command prepared `dev-util/beads` and another command resets that package before the first command's run starts
- **THEN** the first command's run starts with an empty `dev-util/beads` cache instead of failing

### Requirement: Compile cache cleanup at start

Before the first cache-enabled standalone or gated run, `smoke` and `update` SHALL clean the compile cache volume. After requested resets, cleanup SHALL remove packages outside inventory, then caches unused for 30 days, then whole eligible package caches oldest first until the volume fits the budget or no candidates remain. It SHALL prune Go and Zig entries unused for 30 days in kept caches. The budget SHALL apply only at startup.

#### Scenario: Package removed from the overlay

- **WHEN** `dev-util/old` is no longer in the overlay and its cache exists
- **THEN** its cache is removed before the first run

#### Scenario: Over budget

- **WHEN** the package caches total 4 GiB and the budget is 3 GiB with enough eligible caches
- **THEN** whole package caches are removed, least recently used first, until the total is at most 3 GiB

#### Scenario: Update cleans before its first gate

- **WHEN** `update` will gate at least one unit with the compile cache
- **THEN** cleanup runs before that unit's first gated run

#### Scenario: Single type counts both volumes

- **WHEN** a prefix-only command finds 4 GiB of package caches last used by native runs and 1 GiB last used by prefix runs, with a 3 GiB budget
- **THEN** it counts all 5 GiB and evicts eligible package caches oldest first, whichever type last used them
- **AND** an evicted package loses its native part along with the rest of its cache

#### Scenario: Growth during a command

- **WHEN** a build takes the combined cache above its startup budget
- **THEN** no additional budget cleanup runs during that command

### Requirement: Compile cache use is recorded

A package's cache SHALL count as used when a run of either type starting with that cache begins. Cleanup SHALL NOT remove for age or budget a cache used within the last 24 hours, so it never removes a cache that a concurrent smoke command is using. When cleanup leaves the combined size over budget, it SHALL warn with the remaining size and budget in human-readable units and identify the applicable reasons, including recent use or command protection.

#### Scenario: Concurrent command

- **WHEN** one `smoke` command is building `dev-util/crush` and a second command's cleanup finds the caches over budget
- **THEN** the `dev-util/crush` cache is not removed

#### Scenario: Only planned caches remain

- **WHEN** cleanup keeps 46.5 GiB solely because the command needs those caches and the budget is 24 GiB
- **THEN** the warning gives both sizes and explains command protection

### Requirement: Protect the command's planned caches

Cleanup SHALL exclude from budget eviction every package with planned runs for `smoke` and every package needing work for `update`, including units later held or skipped. This protection SHALL leave explicit resets, inventory removal and 30-day expiry in effect.

#### Scenario: Update will gate the oldest package

- **WHEN** the five-day-old `dev-db/dolt` cache is oldest and `update` needs to gate that package
- **THEN** cleanup evicts other eligible caches first and keeps it even if the total remains over budget
- **AND** a package needing work that is subsequently held receives the same protection

#### Scenario: Selected stale package

- **WHEN** `smoke` selects a package unused for 31 days
- **THEN** cleanup still expires its old cache

### Requirement: Recent demand survives budget eviction

Recent demand SHALL sum the apparent bytes of package caches last used within 14 days, before headroom. Budget eviction SHALL retain a marker in the volume with original last use, removal time and removed size. A marker SHALL contribute its former size only while last use qualifies, count as zero stored cache bytes and remain outside budget eviction. Reset, inventory removal and 30-day expiry SHALL clear the corresponding history.

#### Scenario: Separate last use and removal times

- **WHEN** a 3 GiB cache last used 13 days ago was evicted yesterday
- **THEN** it contributes 3 GiB to demand and zero to the stored total
- **AND** two days later it contributes zero demand even though the eviction is still recent

#### Scenario: Reset clears history

- **WHEN** a marked cache is explicitly reset, including with `--no-compile-cache`
- **THEN** its former size and eviction no longer affect later commands

### Requirement: Re-creation is counted on first use

Only the first run of either type that actually starts with a package after a budget eviction SHALL consume its marker. It SHALL count as a recent re-creation if removal was within 14 days. Preparation alone SHALL neither refresh last use nor consume a marker. Each cache SHALL be counted at most once per eviction across types, lanes, repeated gates and concurrent commands.

#### Scenario: Two types and repeated gates

- **WHEN** a package's cache was evicted yesterday and two lanes of each type run twice
- **THEN** only the first run reports re-creation, for a total of one

#### Scenario: Held before first use

- **WHEN** an update prepares a marked cache but the package never reaches its gate
- **THEN** the next command that starts a run within the removal window still counts that re-creation

### Requirement: Resetting compile caches

With `--reset-compile-cache`, `smoke` SHALL delete the whole compile cache of every selected package before the first run: its shared results and both types' private parts, whatever `--type` selects. When fewer than all types are selected, the log SHALL state that the reset covers both types. Caches of packages that are not selected SHALL be kept.

#### Scenario: Reset one package

- **WHEN** the operator runs `smoke --reset-compile-cache crush`
- **THEN** the `dev-util/crush` cache is empty when its first run starts
- **AND** caches of other packages are unchanged

#### Scenario: Reset with no compile cache

- **WHEN** the operator runs `smoke --reset-compile-cache --no-compile-cache crush`
- **THEN** the `dev-util/crush` cache is deleted and the runs use no compile cache

#### Scenario: Reset one type

- **WHEN** the operator runs `smoke --type prefix --reset-compile-cache crush`
- **THEN** the shared results and both types' private parts of the `dev-util/crush` cache are deleted
- **AND** the log states that the reset covered both types

### Requirement: Running without a compile cache

With `--no-compile-cache` on `smoke` or `update`, smoke runs of every type SHALL NOT mount a compile cache volume and SHALL build with ccache and sccache disabled and with the Go, configure, and Zig caches left at Portage's per-build defaults. Cleanup SHALL NOT run.

#### Scenario: Opt-out run

- **WHEN** the operator runs `smoke --no-compile-cache crush`
- **THEN** no run container has a `mndz-smoke-compile-cache` mount
- **AND** the build performs no ccache lookups

#### Scenario: Update opt-out

- **WHEN** the operator runs `update --no-compile-cache crush`
- **THEN** the gated run containers have no compile cache mount and no cleanup runs

#### Scenario: Rust opt-out

- **WHEN** the operator runs `smoke --no-compile-cache hk`
- **THEN** its Rust compiles do not go through sccache

### Requirement: A package's compile cache is used by one run at a time

A run that uses the compile cache SHALL hold that package's cache for the whole run, whatever its smoke type, so two runs never use one package's cache at once, including runs from separate commands. A run that finds its package's cache held SHALL log that it is waiting for it and SHALL start when it is released.

#### Scenario: Two commands smoke the same package

- **WHEN** `update hk` is gating `dev-util/hk` and the operator starts `smoke hk` in another terminal
- **THEN** the `smoke` run logs that it is waiting for the `dev-util/hk` compile cache
- **AND** it starts after the gated run ends

#### Scenario: Native and prefix runs in two commands

- **WHEN** `update hk` is gating the native run of `dev-util/hk` and the operator starts `smoke --type prefix hk`
- **THEN** the prefix run waits for the `dev-util/hk` compile cache and starts after the native run ends

#### Scenario: Different packages run at once

- **WHEN** one command smokes `dev-util/hk` while another smokes `dev-util/usage`
- **THEN** neither run waits for the other's cache
