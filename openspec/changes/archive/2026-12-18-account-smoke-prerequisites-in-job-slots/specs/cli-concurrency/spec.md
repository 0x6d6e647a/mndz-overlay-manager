# Spec Delta

## ADDED Requirements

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
