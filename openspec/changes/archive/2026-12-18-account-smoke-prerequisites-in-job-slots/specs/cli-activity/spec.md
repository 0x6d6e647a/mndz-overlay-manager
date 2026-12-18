# Spec Delta

## ADDED Requirements

### Requirement: Shared smoke prerequisite progress during update

With indicators enabled during normal update apply, the panel SHALL represent shared smoke setup with one `smoke prerequisites` row, subject to folding. It SHALL identify the current operation, including native or prefix where applicable, and show RUNNING during execution or WAITING with the current blocker. The same scheduling state SHALL determine utilization. Shared setup SHALL contribute no package outcomes or pack usage.

#### Scenario: Snapshot and bootstrap run together

- **WHEN** the only executing work with two jobs is a node-gyp bootstrap image build and a smoke tree snapshot
- **THEN** the summary shows `2/2 jobs | 0/1 pack` when space permits, even if a row is folded
- **AND** the visible smoke prerequisites row shows RUNNING and identifies Gentoo tree snapshot creation

#### Scenario: Setup advances through operations

- **WHEN** startup cleanup gives way to smoke image preparation, snapshot creation, sandbox probes and enabled cache maintenance
- **THEN** the same row changes action at each stage without a duplicate smoke image row
- **AND** the row disappears when setup ends even if package gates are still running

#### Scenario: A blocker changes before execution

- **WHEN** compile-cache maintenance waits for a lock and then for execution capacity
- **THEN** the visible WAITING row keeps the operation name and replaces the lock reason with the execution slot reason
- **AND** setup adds zero jobs during both waits and exactly one when the row becomes RUNNING
