# cli-concurrency Specification

## Purpose

Bounded package execution slots (`--jobs`) and bounded check and plan fan-out (`--net-jobs`), plus the nested Go planning work budget and runtime requirements so concurrency is real under blocking IO.

## Requirements

### Requirement: Global jobs flag

The CLI SHALL accept positive integer parallelism options before the subcommand. `--jobs` applies to update, smoke and gencache. `--net-jobs` applies to outdated and update. `--make-jobs` applies to update and smoke. `--xz-threads` applies only to update. Explicit inapplicable flags and nonpositive counts SHALL fail as usage errors before workload setup.

#### Scenario: Explicit jobs limit

- **WHEN** an operator runs `--jobs 2 smoke` against several packages
- **THEN** at most two packages run concurrently

#### Scenario: Explicit net jobs limit

- **WHEN** an operator runs `--net-jobs 2 outdated`
- **THEN** at most two package checks run concurrently

#### Scenario: Jobs flag rejected for outdated

- **WHEN** an operator invokes `--jobs 2 outdated`
- **THEN** the CLI reports that `--jobs` does not apply to this command and starts no package check

#### Scenario: Net jobs flag rejected elsewhere

- **WHEN** an operator invokes `--net-jobs 4 smoke`, `--net-jobs 4 gencache` or `--net-jobs 4 list`
- **THEN** the CLI reports that `--net-jobs` does not apply to this command and starts no work

#### Scenario: Nonpositive net jobs

- **WHEN** an operator invokes `--net-jobs 0 outdated`
- **THEN** the CLI reports that `--net-jobs` requires a positive integer and starts no package check

#### Scenario: Invalid combination

- **WHEN** an operator invokes `--xz-threads 2 smoke`
- **THEN** the CLI reports the inapplicable option and starts no container

### Requirement: Work budget for nested Go planning work

In addition to the package net jobs limit, the program SHALL maintain a separate process-wide work budget for nested Go planning resource units with capacity equal to twice the resolved net jobs limit (`2 * net jobs`, treating non-positive net jobs as 1 before doubling). Package admission and the work budget SHALL use distinct concurrency limiters so nested work cannot deadlock against package slots.

The work budget SHALL gate at least: Go ceiling discovery (the managed-tree go ebuild scan for that discovery), listing upstream versions for a Go package plan, and each go.mod fetch performed for version candidates. At most `2 * net jobs` such work units SHALL be in flight at once across the process for a given command run.

The work budget SHALL NOT replace the net jobs limit for how many package-level check or plan jobs may run concurrently. The work budget SHALL NOT force `update` signed commits or preflight to run concurrently.

#### Scenario: Work budget scales with jobs

- **WHEN** the user runs `outdated` with `--net-jobs 3`
- **THEN** at most six Go planning work units (ceilings discovery, list-versions, or go.mod probes) are in flight at once

#### Scenario: Single job still allows nested overlap

- **WHEN** the user runs `outdated` with `--net-jobs 1` against a Go package that probes multiple go.mod versions
- **THEN** up to two go.mod probes (or other work-budget units) may proceed concurrently while only one package check is admitted

#### Scenario: Package limit unchanged

- **WHEN** the user runs `outdated` with `--net-jobs 2` and more than two packages need checks
- **THEN** at most two package-level check jobs run at the same time regardless of the larger work budget

#### Scenario: Update plan budget follows net jobs

- **WHEN** the user runs `update` with `--jobs 1 --net-jobs 4`
- **THEN** at most eight Go planning work units are in flight at once during the plan phase

#### Scenario: Commits remain sequential

- **WHEN** multiple packages succeed in update phase 1
- **THEN** signed commits still run one after another regardless of `--jobs`, `--net-jobs` and the work budget

### Requirement: Threaded RTS for concurrent package and nested work

The `mndz-overlay-manager` executable and its test suite SHALL be linked with GHC’s threaded runtime (`-threaded`). Concurrent package jobs and nested Go planning units rely on other green threads continuing while one thread blocks on network or other IO. Without the threaded RTS, blocking HTTP MAY freeze the entire process so that only one package job progresses at a time even when the net jobs or jobs limit is greater than one.

The executable SHOULD enable multi-capability RTS defaults (for example `-with-rtsopts=-N`) so multiple OS threads are used when available.

#### Scenario: Multiple packages in flight during long network work

- **WHEN** the user runs `outdated` against more packages than one, with `--net-jobs` greater than 1 (or the default host processor count when that value is greater than 1), and at least one package performs long blocking network work (for example many go.mod probes)
- **THEN** more than one package-level check may be in flight at once, subject to the net jobs limit, rather than only a single package progressing until its network work completes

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

### Requirement: Package execution slots

The manager SHALL bound concurrent package checks and planning by resolved net jobs, and concurrent execution of package and shared steps by resolved jobs. Each package executes at most one step at once. Update SHALL count preparation, pack, gate, publication, repository mutation, executing push, shared image builds and shared smoke setup once per executing step. Dependency, disk admission, image, lock and execution waits SHALL use no slot. Compression waits SHALL retain the job.

#### Scenario: Single slot through push completion

- **WHEN** an update with one slot has a running pack, gate, image build, smoke setup operation or background push
- **THEN** another package step starts only after the active work releases the slot

#### Scenario: Planning not limited by execution slots

- **WHEN** the operator runs `--jobs 1 update` against several packages with a cold check cache and the host reports eight processors
- **THEN** up to eight packages are planned concurrently before any executing step starts

#### Scenario: Waiting for compression occupies the remaining job

- **WHEN** one of two jobs compresses and the other is ready to compress
- **THEN** a third package cannot start execution until a job becomes available

### Requirement: Shared smoke setup uses update execution slots

During `update`, each startup sweep of stale resources, smoke image preparation, Gentoo tree snapshot creation, native or prefix sandbox probe and compile-cache maintenance operation SHALL independently consume one job while executing. Each SHALL receive the priority of work that unlocks dependents, with normal age ordering among equally eligible steps. Waiting for a lock, capacity or readiness and keeping the snapshot available SHALL consume no job.

#### Scenario: Two jobs bound shared and package work

- **WHEN** a bootstrap image build and smoke snapshot creation overlap with two jobs
- **THEN** no third executing step starts until one releases its job, even with progress and metrics disabled
- **AND** packages awaiting the shared prerequisites consume no additional jobs

#### Scenario: Each stage competes for the next grant

- **WHEN** a native probe finishes and the prefix probe becomes ready alongside ordinary work and an older eligible provider that unlocks dependents
- **THEN** the older provider receives the next available job, followed by the probe ahead of ordinary work if both remain eligible

#### Scenario: A single job can reach a gate

- **WHEN** an update with one job completes shared setup and a package is ready to test
- **THEN** the gate can use that job while the shared snapshot remains available and the session remains open

#### Scenario: Cache lock contention

- **WHEN** another process holds the compile-cache lock
- **THEN** other eligible steps can use all jobs during the wait
- **AND** inspection and cleanup run only with the lock and a granted job

#### Scenario: Interrupted or failed setup

- **WHEN** a queued or executing setup operation fails or is cancelled
- **THEN** it leaves no queued request or occupied job and existing gate failure and shutdown rules apply

### Requirement: Ready step selection

The manager SHALL dispatch work only when required execution and exclusive resources are available. Update SHALL prioritize ready work for new job grants that unlocks selected dependents or releases needed storage and choose the oldest ready step among equally eligible work. Repository writes and pack compression retain their existing serialization. Compression within a held job SHALL follow compression request order independently of job priority.

#### Scenario: Ready provider progresses

- **WHEN** a ready provider commit unlocks consumers and an independent package can also start
- **THEN** the scheduler dispatches the provider commit first when both are eligible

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

### Requirement: Combined update package container limit

An update SHALL keep the combined number of live smoke and materialize containers for that run at or below resolved jobs, including sessions waiting to compress. The shared Portage tools container and image build infrastructure are excluded. The limit SHALL apply even with metrics disabled.

#### Scenario: Mixed sessions fill capacity

- **WHEN** one smoke and one materialize container are running under `--jobs 2` alongside the tools container
- **THEN** another package container can start only after one package container has exited

#### Scenario: Single job across cleanup

- **WHEN** an update with one job and disabled metrics finishes a materialization
- **THEN** its container stops before the smoke container starts

### Requirement: Package container removal is confirmed

When Docker reports an error for the removal of a smoke or materialize container, the program SHALL wait up to 60 seconds for Docker to stop listing that container. If it does, the removal SHALL count as successful. A failed listing SHALL NOT count as confirmation.

#### Scenario: Removal already in progress

- **WHEN** removing a container fails because its removal is already in progress, and the container disappears 5 seconds later
- **THEN** the removal counts as successful and other packages start their containers normally

#### Scenario: Container already gone

- **WHEN** removing a container fails and the first listing no longer shows it
- **THEN** the program continues without further waiting

#### Scenario: Second stop press during the wait

- **WHEN** the operator presses Ctrl-C twice while a removal is being confirmed
- **THEN** the wait ends and the shutdown continues

### Requirement: Unconfirmed removal blocks new package containers

When a package container is still listed after the wait, or its absence cannot be confirmed, `update` SHALL log a warning naming it and SHALL start no further smoke or materialize container in that run. Containers already running SHALL continue. A unit that then needs a container SHALL fail with a message saying its container was not started and naming the unconfirmed one. Standalone `smoke` SHALL log the warning and continue.

#### Scenario: Stuck container

- **WHEN** Docker still lists a finished unit's container after 60 seconds while another unit's gate is running
- **THEN** the running gate continues
- **AND** a unit that has not started its container fails, naming the stuck container

#### Scenario: Stuck container in standalone smoke

- **WHEN** Docker still lists a finished run's container after 60 seconds and `smoke` has more runs planned
- **THEN** a warning names the container and the next run starts

### Requirement: Cleanup does not change a finished result

The result of a smoke run or a materialization SHALL be decided by its own work. A failure to remove its container SHALL be reported separately. It SHALL NOT turn a pass into a failure, replace the text of an earlier failure, or change the command's exit status by itself.

#### Scenario: Last run passed

- **WHEN** a unit's final gated run passes and its container's removal cannot be confirmed
- **THEN** the gate passes and the unit goes on to publish and commit
- **AND** a warning names the container

#### Scenario: Build failed and cleanup failed

- **WHEN** a run fails in its package step and its container's removal also fails
- **THEN** the run is reported as `fail: build` with the build's own reason
