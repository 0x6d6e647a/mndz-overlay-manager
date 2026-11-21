# cli-concurrency Specification

## Purpose

Bounded package-level job pool (`--jobs`) shared by concurrent check and apply paths, plus nested Go planning work budget and runtime requirements so concurrency is real under blocking IO.

## Requirements

### Requirement: Global jobs flag

The CLI SHALL accept positive integer parallelism options before the subcommand. `--jobs` applies to outdated, update, smoke and gencache. `--make-jobs` applies to update and smoke. `--xz-threads` applies only to update. Explicit inapplicable flags and nonpositive counts SHALL fail as usage errors before workload setup.

#### Scenario: Explicit jobs limit

- **WHEN** an operator runs `--jobs 2 outdated`
- **THEN** at most two package checks run concurrently

#### Scenario: Invalid combination

- **WHEN** an operator invokes `--xz-threads 2 smoke`
- **THEN** the CLI reports the inapplicable option and starts no container

### Requirement: Work budget for nested Go planning work

In addition to the package job limit, the program SHALL maintain a separate process-wide work budget for nested Go planning resource units with capacity equal to twice the resolved package jobs limit (`2 * jobs`, treating non-positive jobs as 1 before doubling). Package admission and the work budget SHALL use distinct concurrency limiters so nested work cannot deadlock against package slots.

The work budget SHALL gate at least: Go ceiling discovery (the managed-tree go ebuild scan for that discovery), listing upstream versions for a Go package plan, and each go.mod fetch performed for version candidates. At most `2 * jobs` such work units SHALL be in flight at once across the process for a given command run.

The work budget SHALL NOT replace the package job limit for how many package-level check or apply jobs may run concurrently. The work budget SHALL NOT force `update` signed commits or preflight to run concurrently.

#### Scenario: Work budget scales with jobs

- **WHEN** the user runs `outdated` with `--jobs 3`
- **THEN** at most six Go planning work units (ceilings discovery, list-versions, or go.mod probes) are in flight at once

#### Scenario: Single job still allows nested overlap

- **WHEN** the user runs `outdated` with `--jobs 1` against a Go package that probes multiple go.mod versions
- **THEN** up to two go.mod probes (or other work-budget units) may proceed concurrently while only one package job is admitted

#### Scenario: Package limit unchanged

- **WHEN** the user runs `outdated` with `--jobs 2` and more than two packages need checks
- **THEN** at most two package-level check jobs run at the same time regardless of the larger work budget

#### Scenario: Commits remain sequential

- **WHEN** multiple packages succeed in update phase 1
- **THEN** signed commits still run one after another regardless of `--jobs` and the work budget

### Requirement: Threaded RTS for concurrent package and nested work

The `mndz-overlay-manager` executable and its test suite SHALL be linked with GHC’s threaded runtime (`-threaded`). Concurrent package jobs and nested Go planning units rely on other green threads continuing while one thread blocks on network or other IO. Without the threaded RTS, blocking HTTP MAY freeze the entire process so that only one package job progresses at a time even when the jobs limit is greater than one.

The executable SHOULD enable multi-capability RTS defaults (for example `-with-rtsopts=-N`) so multiple OS threads are used when available.

#### Scenario: Multiple packages in flight during long network work

- **WHEN** the user runs `outdated` against more packages than one, with `--jobs` greater than 1 (or the default host processor count when that value is greater than 1), and at least one package performs long blocking network work (for example many go.mod probes)
- **THEN** more than one package-level check may be in flight at once, subject to the jobs limit, rather than only a single package progressing until its network work completes

### Requirement: Command defaults and independent tool counts

Resolve counts once at startup. Let C be the detected processor count, at least one. Default jobs SHALL be min(2,C) for update, one for smoke and C for outdated and gencache. Each applicable omitted tool count SHALL be max(1,floor(C/jobs)). Each explicit positive count wins independently, including above C.

#### Scenario: Defaults and overrides

- **WHEN** a host reports eight processors
- **THEN** plain update resolves to 2/4/4 jobs/make jobs/xz threads, and `--jobs 1 --xz-threads 12 update` resolves to 1/8/12

### Requirement: Package execution slots

The manager SHALL bound concurrent package checks, planning, and executing package steps by resolved jobs. Each package executes at most one step at once. Update SHALL count preparation, pack, gate, publication, repository mutation, executing push and shared image build (once). Waiting for a dependency, disk admission, image, packer, lock or execution slot SHALL consume no slot.

#### Scenario: Single slot through push completion

- **WHEN** an update with one slot has a running pack, gate, image build or background push
- **THEN** another package step starts only after the active work releases the slot

### Requirement: Ready step selection

The manager SHALL dispatch work only when required execution and exclusive resources are available. Update SHALL prioritize ready work that unlocks selected dependents or releases needed storage and choose the oldest ready step among equally eligible work. Repository writes and pack compression retain their existing serialization.

#### Scenario: Ready provider progresses

- **WHEN** a ready provider commit unlocks consumers and an independent package can also start
- **THEN** the scheduler dispatches the provider commit first when both are eligible
