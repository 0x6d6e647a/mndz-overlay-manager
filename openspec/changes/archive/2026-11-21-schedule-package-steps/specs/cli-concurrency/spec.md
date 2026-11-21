## MODIFIED Requirements

### Requirement: Global jobs flag

The CLI SHALL accept positive integer parallelism options before the subcommand. `--jobs` applies to outdated, update, smoke and gencache. `--make-jobs` applies to update and smoke. `--xz-threads` applies only to update. Explicit inapplicable flags and nonpositive counts SHALL fail as usage errors before workload setup.

#### Scenario: Explicit jobs limit

- **WHEN** an operator runs `--jobs 2 outdated`
- **THEN** at most two package checks run concurrently

#### Scenario: Invalid combination

- **WHEN** an operator invokes `--xz-threads 2 smoke`
- **THEN** the CLI reports the inapplicable option and starts no container

## REMOVED Requirements

### Requirement: Default jobs is host processor count

**Reason**: Superseded by the shared execution and tool limits.
**Migration**: Use command defaults, package execution slots and explicit tool counts as specified below.

### Requirement: Job pool applies to package checks and apply phase one

**Reason**: Superseded by the shared execution and tool limits.
**Migration**: Use command defaults, package execution slots and explicit tool counts as specified below.

### Requirement: Jobs sets build parallelism for smoke

**Reason**: Superseded by the shared execution and tool limits.
**Migration**: Use command defaults, package execution slots and explicit tool counts as specified below.

## ADDED Requirements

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
