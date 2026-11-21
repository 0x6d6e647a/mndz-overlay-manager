## MODIFIED Requirements

### Requirement: Gate waits are visible

When indicators are enabled, a gate waiting for an execution slot SHALL show a status naming that wait. A unit waiting at its gate for an overlay dependency SHALL show a status naming the dependency. During a gated run the row SHALL name the lane label of the run in progress when the run has one.

#### Scenario: Waiting on a dependency

- **WHEN** `codex-acp` waits at its gate for `dev-util/codex`
- **THEN** its package row shows a status naming `dev-util/codex`

#### Scenario: Lane run in progress

- **WHEN** the tilde-lane gated run of `dev-util/beads-1.3.5` is active
- **THEN** the beads row's status includes `dev-lang/go ~amd64`
