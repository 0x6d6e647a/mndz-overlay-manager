## REMOVED Requirements

### Requirement: Runs are sequential in a stable order

**Reason**: Superseded by the shared execution and tool limits.
**Migration**: Use `--jobs 1` for serial packages.

## ADDED Requirements

### Requirement: Stable order within each package

Smoke SHALL run up to the resolved jobs count of distinct packages concurrently. Within each package all PVs and lanes run sequentially in ascending version order and plain before tilde. With one slot preserve package-key order. Each emerge runs one package job.

#### Scenario: Only one selected package

- **WHEN** four slots are available for one package with two versions and multiple lanes
- **THEN** at most one of its runs executes at any time
