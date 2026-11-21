## REMOVED Requirements

### Requirement: Gated runs go through one smoke lane

**Reason**: Superseded by the shared execution and tool limits.
**Migration**: Set `--jobs 1` for serial execution.

## MODIFIED Requirements

### Requirement: Gates wait for overlay dependencies updated in the same run

A unit's gate SHALL wait while any other package that is selected in this run, still has work in progress, and is named by an atom in the `DEPEND`, `BDEPEND`, `RDEPEND`, `IDEPEND`, or `PDEPEND` of the unit's rewritten ebuild. Work in progress means not yet committed, failed, held, or soft-skipped. Only the gate waits; earlier steps SHALL NOT. A waiting unit SHALL NOT hold a package job slot.

#### Scenario: Dependent waits at its gate

- **WHEN** `update codex codex-acp` runs and `codex-acp`'s rewritten ebuild depends on `dev-util/codex`
- **THEN** `codex-acp` may build its crates tarball while `codex` builds
- **AND** `codex-acp`'s gate does not start until `codex` has committed or failed

#### Scenario: Unselected dependency does not wait

- **WHEN** `update codex-acp` runs without `codex` selected
- **THEN** `codex-acp`'s gate does not wait on `codex`

## ADDED Requirements

### Requirement: Independent gates share package slots

Independent gates SHALL be eligible concurrently within the command’s slots. All versions and lanes of one package SHALL remain sequential. An executing gate holds one slot. Preserve per-unit snapshots, dependency settlement, cycle failures, holds, gate-before-publish ordering and per-unit cancellation cleanup.

#### Scenario: Two eligible gates

- **WHEN** two slots are free and unrelated packages reach their gates
- **THEN** both can test concurrently, each against its own snapshot; at one slot only one can run
