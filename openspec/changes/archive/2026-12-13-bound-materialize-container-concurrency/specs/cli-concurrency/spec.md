# Spec Delta

## MODIFIED Requirements

### Requirement: Package execution slots

The manager SHALL bound concurrent package checks and planning by resolved net jobs, and concurrent executing package steps by resolved jobs. Each package executes at most one step at once. Update SHALL count preparation, pack, gate, publication, repository mutation, executing push and shared image build (once) as executing steps. Dependency, disk admission, image, lock and execution waits SHALL use no slot. Compression waits SHALL retain the job.

#### Scenario: Single slot through push completion

- **WHEN** an update with one slot has a running pack, gate, image build or background push
- **THEN** another package step starts only after the active work releases the slot

#### Scenario: Planning not limited by execution slots

- **WHEN** the operator runs `--jobs 1 update` against several packages with a cold check cache and the host reports eight processors
- **THEN** up to eight packages are planned concurrently before any executing step starts

#### Scenario: Waiting for compression occupies the remaining job

- **WHEN** one of two jobs compresses and the other is ready to compress
- **THEN** a third package cannot start execution until a job becomes available

### Requirement: Ready step selection

The manager SHALL dispatch work only when required execution and exclusive resources are available. Update SHALL prioritize ready work for new job grants that unlocks selected dependents or releases needed storage and choose the oldest ready step among equally eligible work. Repository writes and pack compression retain their existing serialization. Compression within a held job SHALL follow compression request order independently of job priority.

#### Scenario: Ready provider progresses

- **WHEN** a ready provider commit unlocks consumers and an independent package can also start
- **THEN** the scheduler dispatches the provider commit first when both are eligible

## ADDED Requirements

### Requirement: Combined update package container limit

An update SHALL keep the combined number of live smoke and materialize containers for that run at or below resolved jobs, including sessions waiting to compress. The shared Portage tools container and image build infrastructure are excluded. The limit SHALL apply even with metrics disabled.

#### Scenario: Mixed sessions fill capacity

- **WHEN** one smoke and one materialize container are running under `--jobs 2` alongside the tools container
- **THEN** another package container can start only after one package container has exited

#### Scenario: Single job across cleanup

- **WHEN** an update with one job and disabled metrics finishes a materialization
- **THEN** its container stops before the smoke container starts
