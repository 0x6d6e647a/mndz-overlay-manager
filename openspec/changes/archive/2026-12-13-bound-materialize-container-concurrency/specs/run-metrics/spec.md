# Spec Delta

## ADDED Requirements

### Requirement: Update package container occupancy

Each recorded update sample SHALL include the current and peak combined number of live materialize and smoke containers for that run. The peak SHALL include sessions between samples and exclude Portage tools and image build containers.

#### Scenario: Short mixed overlap

- **WHEN** one smoke container stays live and a materialize container starts and stops between samples while tools are running
- **THEN** the next sample reports one live package container and a peak of at least two

### Requirement: Compression wait diagnostics

Recorded update pack waits SHALL retain their duration, kind and capacity and distinguish immediate admission from contention with an owner or earlier waiter. For a contended materialize session the record SHALL identify the container and report current memory in bytes at wait entry and exit when available. Missing measurements SHALL be distinguishable from zero and SHALL NOT fail the operation.

#### Scenario: Immediate compression

- **WHEN** a job requests an idle compressor with no queue
- **THEN** the pack span indicates immediate admission without an intervening jobs wait

#### Scenario: Contended compression

- **WHEN** a package waits behind another request and both memory readings succeed
- **THEN** the pack wait identifies contention and both current readings independently of the container lifetime peak

#### Scenario: Missing cgroup at cancellation

- **WHEN** a contended wait is cancelled and the final memory reading is unavailable
- **THEN** the wait ends with its cancellation outcome and missing reading, preserving any entry reading
