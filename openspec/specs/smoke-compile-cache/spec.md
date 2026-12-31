# smoke-compile-cache Specification

## Purpose

Keep compiler and configure results from `smoke` builds between runs, isolated per package, so repeated builds of the same overlay package reuse earlier work without one package being able to influence another's builds.

## Requirements

### Requirement: Per-package compile cache volume

Unless `--no-compile-cache` is given, each smoke run container SHALL mount, for the package under test, parts of the subdirectory `<category>/<package>` of the volume `mndz-smoke-compile-cache` as its compile cache: the package's shared Go and Rust results and the private part of the run's smoke type. The volume SHALL persist across smoke commands. The container SHALL NOT see any other package's cache, the other type's private part, or cleanup's records.

#### Scenario: Cache persists across commands

- **WHEN** `smoke --type native crush` runs twice, in two separate commands
- **THEN** both runs mount the same `dev-util/crush` part of `mndz-smoke-compile-cache`

#### Scenario: Other packages are not visible

- **WHEN** a process in the run container for `dev-util/crush` lists or opens paths outside its compile cache directory
- **THEN** it cannot reach the cache of any other package

#### Scenario: Each type keeps ccache, configure and Zig results private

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

#### Scenario: Single-type command counts all package caches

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

### Requirement: Compile cache size budget

The config key `smoke-compile-cache-max-size` SHALL default to `"auto"` and accept `"auto"` or a non-negative byte size with an optional `KiB`, `MiB` or `GiB` suffix. Invalid values SHALL be configuration errors. An explicit size SHALL override automatic sizing subject to the free-space ceiling with a 2 GiB reserve. Within one package's cache, ccache SHALL be limited to the smaller of 1 GiB and the budget, and sccache to the smaller of 4 GiB and the budget.

#### Scenario: Default budget

- **WHEN** the config file has no `smoke-compile-cache-max-size` on a 100 GiB filesystem with 60 GiB available, 20 GiB cached and 30 GiB recent demand
- **THEN** the budget is 50 GiB, the same as with `"auto"`

#### Scenario: Little free space

- **WHEN** an explicit `"24GiB"` is configured, eligible caches use 1 GiB and the volume filesystem has 1.5 GiB free
- **THEN** the budget is 0.5 GiB and cleanup removes eligible caches to fit it

#### Scenario: Invalid size

- **WHEN** the config file sets `smoke-compile-cache-max-size = "lots"`
- **THEN** the program reports a configuration error and exits with status `1`

#### Scenario: Per-package Rust cache limit

- **WHEN** the budget is 24 GiB and one package's Rust results grow past 4 GiB
- **THEN** sccache drops that package's least recently used Rust entries to stay within 4 GiB

### Requirement: Protect the command's planned caches

Cleanup SHALL exclude from budget eviction every package with planned runs for `smoke` and every package needing work for `update`, including units later held or skipped. This protection SHALL leave explicit resets, inventory removal and 30-day expiry in effect.

#### Scenario: Update will gate the oldest package

- **WHEN** the five-day-old `dev-db/dolt` cache is oldest and `update` needs to gate that package
- **THEN** cleanup evicts other eligible caches first and keeps it even if the total remains over budget
- **AND** a package needing work that is subsequently held receives the same protection

#### Scenario: Selected stale package

- **WHEN** `smoke` selects a package unused for 31 days
- **THEN** cleanup still expires its old cache

### Requirement: Automatic compile cache budget

The automatic target SHALL be the larger of half the volume filesystem capacity and 110% of recent demand. The automatic reserve SHALL be the larger of 24 GiB and 10% of capacity. For either mode the effective budget SHALL be the smaller of its target and the free-space ceiling. That ceiling SHALL be the apparent cache total before cleanup plus available bytes on that filesystem minus the applicable reserve, floored at zero.

#### Scenario: Demand above half capacity

- **WHEN** a 100 GiB filesystem has 54 GiB available, 40 GiB cached and 60 GiB recent demand including evictions
- **THEN** the automatic budget is 66 GiB

#### Scenario: Free space limits automatic sizing

- **WHEN** a 100 GiB filesystem has 20 GiB available and 30 GiB cached
- **THEN** the automatic budget is 26 GiB
- **AND** an explicit `"48GiB"` under the same conditions gives 48 GiB

#### Scenario: No space above the reserve

- **WHEN** available bytes plus the current cache total fall below the reserve
- **THEN** the budget is zero and protection still applies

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

### Requirement: Report cleanup removals

Whenever enabled cleanup removes package caches, the command SHALL log one summary giving the count, total apparent size removed, reasons and size kept. For budget removals it SHALL also give their count and bytes, the budget and the age of the most recently used cache among them. Expiring a marker alone SHALL NOT count as evicting its contents again.

#### Scenario: Budget removals

- **WHEN** cleanup removes 33 caches totaling 17.7 GiB for a 24 GiB budget, the newest last used a day ago
- **THEN** one line gives those figures and the remaining size

#### Scenario: Ordinary turnover

- **WHEN** cleanup removes two idle caches and one package outside inventory
- **THEN** one line reports both reasons without attributing them to the budget

### Requirement: Warn about oversized overrides

At every successful cache cleanup where the configured size strictly exceeds the automatic budget from the same inspection, the command SHALL warn with both values, the explicit reserve, any lower effective size and how to select `"auto"`. It SHALL honor the override subject to its own ceiling. This warning SHALL be independent of eviction, recent demand signals and advice cooldown.

#### Scenario: Repeated explicit override

- **WHEN** `smoke` and gated `update` each use `"80GiB"` an hour apart with an automatic budget of 50 GiB and adequate space
- **THEN** both warn at cleanup and both use 80 GiB even if neither evicts anything

#### Scenario: Constrained override

- **WHEN** an 80 GiB override is limited to 48 GiB and automatic sizing gives 26 GiB
- **THEN** the warning identifies all three sizes

#### Scenario: No oversized override

- **WHEN** the configured size equals or falls below the automatic budget, automatic sizing is used, or caching is disabled
- **THEN** there is no override warning

### Requirement: Detect harmful budget evictions

Budget advice SHALL be eligible only when raw recent demand exceeds the effective budget and either budget cleanup removed at least 1 GiB in total from caches used within seven days or at least one run encountered a recent re-creation. The warning SHALL give the budget, raw demand, recently removed bytes, newest relevant last-use age when available and actual re-creation count.

#### Scenario: Threshold reached

- **WHEN** demand exceeds the budget and cleanup evicts two 512 MiB caches last used three days ago
- **THEN** advice qualifies even without a re-creation

#### Scenario: Re-creation without new removals

- **WHEN** demand exceeds the budget and one run re-creates a cache evicted yesterday with no new evictions
- **THEN** advice qualifies and reports one re-creation and zero newly removed bytes

#### Scenario: Normal turnover or headroom alone

- **WHEN** only caches last used eight days ago are evicted and no recent re-creation occurs
- **THEN** no advice qualifies
- **AND** even a recent re-creation does not qualify when 76 GiB of demand fits an 80 GiB budget

### Requirement: Recommend a compile cache setting

Advice SHALL prefer `smoke-compile-cache-max-size = "auto"` when automatic sizing covers 110% of raw demand before 4 GiB rounding. Otherwise it SHALL suggest that target rounded up to a multiple of 4 GiB, capped at the automatic free-space ceiling rounded down to a multiple of 4 GiB, only if that increases the budget. If no increase fits it SHALL explain the free-space limit and reserve without suggesting a size.

#### Scenario: Automatic sizing covers unrounded demand

- **WHEN** advice is due for 70 GiB of demand, a 24 GiB budget and a 77 GiB automatic budget
- **THEN** the recommendation is `"auto"` even though rounding would give 80 GiB

#### Scenario: Partial increase fits

- **WHEN** advice is due for 76 GiB of demand, a 24 GiB budget and an automatic ceiling of 81 GiB
- **THEN** the recommendation is `smoke-compile-cache-max-size = "80GiB"`

#### Scenario: Free space prevents growth

- **WHEN** advice is due with an automatic budget limited to 26 GiB by a 24 GiB reserve
- **THEN** it identifies free space on the volume filesystem as the limit and suggests freeing space or moving Docker data

### Requirement: Deliver budget advice once per day

Eligible advice SHALL be logged after the `smoke` summary or at gated `update` session close, including with `--no-progress`, without changing stdout. Interrupted commands SHALL skip advice. At delivery the program SHALL suppress repeats within 24 hours unless the suggested size grew by at least 25% since the last delivery. Only delivered advice SHALL start the cooldown.

#### Scenario: Concurrent completions

- **WHEN** two commands qualify for the same advice and finish minutes apart
- **THEN** only the first logs it

#### Scenario: Material increase

- **WHEN** three hours after an 80 GiB suggestion the new suggestion is 100 GiB
- **THEN** advice is delivered again

#### Scenario: Interrupted gate

- **WHEN** an update stops before advice delivery
- **THEN** it issues no advice and leaves the next eligible command's cooldown unchanged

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

With `--reset-compile-cache`, `smoke` SHALL delete the whole compile cache of every selected package before the first run: its shared results and both types' private parts, whatever `--type` selects. When fewer than all types are selected, the log SHALL state that the reset covers both types. Caches of packages that are not selected SHALL be kept.

#### Scenario: Reset one package

- **WHEN** the operator runs `smoke --reset-compile-cache crush`
- **THEN** the `dev-util/crush` cache is empty when its first run starts
- **AND** caches of other packages are unchanged

#### Scenario: Reset with no compile cache

- **WHEN** the operator runs `smoke --reset-compile-cache --no-compile-cache crush`
- **THEN** the `dev-util/crush` cache is deleted and the runs use no compile cache

#### Scenario: Reset with one type selected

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

#### Scenario: Next run after a release

- **WHEN** a command's native run of `dev-util/hk` ends while the command is starting programs for other packages, and no other run or reset holds the `dev-util/hk` compile cache
- **THEN** the command's prefix run of `dev-util/hk` starts without logging that it is waiting for that cache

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

### Requirement: Unreadable packages keep their compile cache

A package whose overlay directory is unreadable, as `ebuild-discovery` defines it, SHALL count as a package of the overlay when `smoke` or `update` cleans the compile cache. Its cache SHALL NOT be removed as outside inventory.

#### Scenario: Package directory cannot be listed

- **WHEN** the directory of `dev-util/codex` cannot be listed, its compile cache was used yesterday, and `update` gates another package
- **THEN** the cache of `dev-util/codex` is still there after the cleanup
