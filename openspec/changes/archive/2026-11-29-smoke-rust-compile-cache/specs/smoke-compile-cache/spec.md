# Spec Delta

## ADDED Requirements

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

## MODIFIED Requirements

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

### Requirement: Running without a compile cache

With `--no-compile-cache` on `smoke` or `update`, smoke runs SHALL NOT mount the compile cache volume and SHALL build with ccache and sccache disabled and with the Go, configure, and Zig caches left at Portage's per-build defaults. Cleanup SHALL NOT run.

#### Scenario: Opt-out run

- **WHEN** the operator runs `smoke --no-compile-cache crush`
- **THEN** the run container has no `mndz-smoke-compile-cache` mount
- **AND** the build performs no ccache lookups

#### Scenario: Update opt-out

- **WHEN** the operator runs `update --no-compile-cache crush`
- **THEN** the gated run containers have no `mndz-smoke-compile-cache` mount and no cleanup runs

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
