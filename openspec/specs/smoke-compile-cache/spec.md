# smoke-compile-cache Specification

## Purpose

Keep compiler and configure results from `smoke` builds between runs, isolated per package, so repeated builds of the same overlay package reuse earlier work without one package being able to influence another's builds.

## Requirements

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

### Requirement: Compile cache directories are prepared before the run

Before creating a run container, `smoke` SHALL ensure the package's cache directory exists in the volume, writable by Portage's build user, using a container that runs only the program's own commands. A run SHALL NOT fail because its cache directory did not exist yet.

#### Scenario: First smoke of a package

- **WHEN** `smoke beads` runs and the volume has no `dev-util/beads` directory
- **THEN** the directory is created before the run container is created
- **AND** the build can write to it

### Requirement: Dependencies share the run's cache

Packages built from source in a run's dependencies step SHALL use the compile cache of the package under test.

#### Scenario: Dependency compiled in a run

- **WHEN** the dependencies step of `dev-util/node-gyp`'s run compiles a Gentoo dependency from source
- **THEN** that dependency's compiler results are stored in the `dev-build/node-gyp` cache

### Requirement: C and C++ compiles are cached

Smoke builds SHALL cache C and C++ compiler results with ccache in the package's compile cache. A cached result SHALL remain usable after the smoke image is rebuilt with the same compiler version, and after a version or revision bump of the package when the compiled sources and flags are unchanged.

#### Scenario: Rebuild of the same version

- **WHEN** a C package is smoke-built twice with no change
- **THEN** the second build's compiles are ccache hits

#### Scenario: Revision bump

- **WHEN** `cat/pkg-1.0-r1` was smoke-built and then `cat/pkg-1.0-r2` with the same sources and flags is built
- **THEN** the second build's compiles are ccache hits

### Requirement: ccache settings cannot be changed by a build

ccache SHALL read its configuration only from a file outside the compile cache that the build cannot write. Settings in a file a build writes into the cache SHALL have no effect on later builds.

#### Scenario: Build writes a cache configuration file

- **WHEN** a build writes a `ccache.conf` into its compile cache directory
- **THEN** later builds of that package ignore it

### Requirement: Go build results are cached

Smoke builds of Go packages SHALL keep Go's build cache in the package's compile cache and SHALL build with path trimming, so results are reused across smoke commands and across version or revision bumps whose sources are unchanged.

#### Scenario: Second smoke of a Go package

- **WHEN** a Go package is smoke-built twice in separate commands
- **THEN** the second build reuses cached Go results and adds few new cache entries

### Requirement: Go does not trim the persistent cache

Go's automatic trimming of build cache entries unused for five days SHALL NOT run against the compile cache during smoke builds. Cache age SHALL be managed only by smoke's own cleanup.

#### Scenario: Weeks between smoke commands

- **WHEN** a Go package was last smoke-built 20 days ago and is built again
- **THEN** cache entries from the earlier build that this build does not reuse are still present after it

### Requirement: Go trim suppression is checked

When the compile cache is on, the first time a smoke command builds with a given Go version, it SHALL check in the container that Go's trimming is still suppressed. A failed check SHALL log a warning naming the Go version, SHALL be recorded in run metrics, and SHALL NOT change the run's outcome or turn off the cache.

#### Scenario: Go stops honoring the suppression

- **WHEN** a newer Go version trims the cache despite the suppression
- **THEN** `smoke` logs a warning that Go cache trimming is not suppressed for that version
- **AND** the run's result is decided as if the check had passed

#### Scenario: Same Go version twice

- **WHEN** two runs in one command install the same Go version
- **THEN** the check runs once

### Requirement: Configure results are cached per package, ABI, and lane

For packages configured through Portage's `econf`, smoke builds SHALL load and save autoconf results in a cache kept per built package, ABI, and lane inside the run's compile cache. Results about the environment, libraries, and the install program SHALL NOT be cached.

#### Scenario: Plain and tilde lanes

- **WHEN** a dependency is configured in the plain-lane run and again in the tilde-lane run
- **THEN** each lane uses its own configure cache

### Requirement: Configure failures name the configure cache

When a run fails in a `src_configure` phase that used a configure cache, the run's error output SHALL state that a configure cache was in use and that `--no-compile-cache` runs without it.

#### Scenario: Stale configure cache

- **WHEN** a dependency's `src_configure` fails during a run with the configure cache in use
- **THEN** the logged failure for that run mentions the configure cache and `--no-compile-cache`

### Requirement: Zig results are cached

Smoke builds of packages that use Portage's Zig support SHALL keep Zig's global cache in the package's compile cache.

#### Scenario: Zig package rebuilt

- **WHEN** a Zig package is smoke-built twice in separate commands
- **THEN** the second build finds the first build's Zig cache entries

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

### Requirement: Compile cache use is recorded

A package's cache SHALL count as used when a run starting with that cache begins. Cleanup SHALL NOT remove for age or budget a cache used within the last 24 hours, so it never removes a cache that a concurrent smoke command is using. When only such caches remain over budget, it SHALL log a warning.

#### Scenario: Concurrent command

- **WHEN** one `smoke` command is building `dev-util/crush` and a second command's cleanup finds the caches over budget
- **THEN** the `dev-util/crush` cache is not removed

### Requirement: Compile cache size budget

The budget SHALL be the config key `smoke-compile-cache-max-size`, a byte size with an optional `KiB`, `MiB`, or `GiB` suffix, defaulting to `24GiB`. Cleanup SHALL also lower the budget so that at least 2 GiB stays free on the filesystem holding Docker volumes. An invalid value SHALL be a configuration error. Within one package's cache, ccache SHALL be limited to the smaller of 1 GiB and the budget, and sccache to the smaller of 4 GiB and the budget.

#### Scenario: Default budget

- **WHEN** the config file has no `smoke-compile-cache-max-size`
- **THEN** cleanup keeps the caches at or below 24 GiB

#### Scenario: Little free space

- **WHEN** the caches use 1 GiB and the volume filesystem has 1.5 GiB free
- **THEN** cleanup removes caches until at least 2 GiB is free

#### Scenario: Invalid size

- **WHEN** the config file sets `smoke-compile-cache-max-size = "lots"`
- **THEN** the program reports a configuration error and exits with status `1`

#### Scenario: Per-package Rust cache limit

- **WHEN** the budget is 24 GiB and one package's Rust results grow past 4 GiB
- **THEN** sccache drops that package's least recently used Rust entries to stay within 4 GiB

### Requirement: Cleanup failure disables the cache for the command

When preparing or cleaning the compile cache fails, `smoke` SHALL log a warning naming the cause and SHALL run every run of that command as if `--no-compile-cache` had been given. An interrupt, termination or cancellation that arrives while the cache is being prepared or cleaned SHALL NOT count as a failure. The command, or the `update` gate session preparing the cache, SHALL stop without logging a compile-cache warning and SHALL NOT start any run.

#### Scenario: Helper container fails

- **WHEN** the container that cleans the compile cache exits non-zero
- **THEN** `smoke` logs a warning and the runs proceed without a compile cache

#### Scenario: Ctrl-C while the cache is prepared

- **WHEN** the operator presses Ctrl-C while `smoke crush` is preparing the compile cache
- **THEN** no `running without the compile cache` warning is logged
- **AND** no smoke run starts and the command exits with status 130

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

### Requirement: Per-run compile cache report

After each run that used the compile cache, `smoke` SHALL log one line naming the run's ebuild atom and lane label, with that run's ccache hits and misses, its Rust cache hits and misses, the number of Go cache entries added, and the Go trim check result when one ran. The stdout result line SHALL be unchanged.

#### Scenario: Report after a Go run

- **WHEN** the run of `dev-util/crush-0.101.0` finishes with the compile cache on
- **THEN** a log line for that run reports its ccache hits and misses and its Go cache entries added

#### Scenario: Report after a Rust run

- **WHEN** the run of `dev-util/hk-2.14.0` finishes with the compile cache on
- **THEN** its log line reports the Rust cache hits and misses of every package the run compiled

### Requirement: Rust compiles are cached

Smoke builds SHALL cache `rustc` results with sccache in the package's compile cache. A cached result SHALL be reused when the same package version is built again with the same Rust version, and after a version or revision bump of the package for crates whose sources, flags, and dependencies are unchanged.

#### Scenario: Rebuild of the same version

- **WHEN** a Cargo package is smoke-built twice with the same Rust version and no change
- **THEN** the second build's cacheable Rust compiles are sccache hits

#### Scenario: Version bump with unchanged dependencies

- **WHEN** `media-gfx/cadcraft-0.20.1` was smoke-built and then `media-gfx/cadcraft-0.20.0` is built with the same Rust version and the same vendored crates
- **THEN** the second build's cacheable compiles of crates.io crates are sccache hits
- **AND** its own workspace crates, whose version changed, are compiled

#### Scenario: Different Rust versions do not share entries

- **WHEN** the plain-lane run uses one Rust version and the tilde-lane run another
- **THEN** each lane's Rust compiles are stored separately in the package's cache

### Requirement: Smoke builds remap build paths in Rust output

Rust compiles in smoke runs with the compile cache on SHALL remap the Portage build directory and the package source directory to fixed prefixes. Path strings that `rustc` embeds in built files SHALL therefore not name the run's build directory.

#### Scenario: Panic location in a smoke-built binary

- **WHEN** a smoke-built binary reports a source location from a crate
- **THEN** the path starts with `/build/` instead of `/var/tmp/portage/`

### Requirement: C compiled by Rust build scripts uses ccache only

C and C++ that Rust build scripts compile through the system compiler SHALL be cached by ccache and SHALL NOT also be routed through sccache.

#### Scenario: Crate with bundled C

- **WHEN** a smoke build compiles a crate whose build script compiles C
- **THEN** those C compiles are counted as ccache lookups
- **AND** they are not counted as sccache compiles

### Requirement: sccache does not build itself

When the package under test is `dev-util/sccache`, its run SHALL compile Rust without sccache. The C, Go, configure, and Zig caches SHALL still apply.

#### Scenario: Smoke of an sccache bump

- **WHEN** `smoke` builds `dev-util/sccache-0.20.2` with the compile cache on
- **THEN** its Rust compiles do not go through sccache
- **AND** its run reports no Rust cache hits or misses

### Requirement: A package's compile cache is used by one run at a time

A run that uses the compile cache SHALL hold that package's cache for the whole run, so two runs never use one package's cache at once, including runs from separate commands. A run that finds its package's cache held SHALL log that it is waiting for it and SHALL start when it is released.

#### Scenario: Two commands smoke the same package

- **WHEN** `update hk` is gating `dev-util/hk` and the operator starts `smoke hk` in another terminal
- **THEN** the `smoke` run logs that it is waiting for the `dev-util/hk` compile cache
- **AND** it starts after the gated run ends

#### Scenario: Different packages run at once

- **WHEN** one command smokes `dev-util/hk` while another smokes `dev-util/usage`
- **THEN** neither run waits for the other's cache
