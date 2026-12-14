# Spec Delta

## MODIFIED Requirements

### Requirement: One update apply panel for overlay wait admission

With indicators enabled, `update` SHALL use one apply panel across all overlay admission waves. Its package total SHALL include withheld packages awaiting an outcome. A withheld row SHALL name its provider until admission or failure. Packages awaiting materialize image preparation SHALL show WAITING until it succeeds or fails. These provider and image waits SHALL consume no job slot.

#### Scenario: Ralph waits in the same panel as bun-bin

- **WHEN** indicators are enabled, bun-bin needs work, and ralph-tui is withheld
- **THEN** the apply multi-progress panel shows bun-bin as in-flight (or completed) and ralph-tui as waiting on `dev-lang/bun-bin`
- **AND** there is not a second apply panel opened solely because ralph-tui was withheld
- **AND** admitted providers and independent packages may run concurrently up to the `--jobs` limit

#### Scenario: Waiting is not hard-fail presentation

- **WHEN** ralph-tui is waiting on bun-bin
- **THEN** waiting alone counts as neither a skip nor a failure
- **AND** after admission the row remains WAITING in the same panel until execution starts or the package fails

#### Scenario: Full-path waits on ensure in the same panel

- **WHEN** indicators are enabled, a full-path Go package is admitted for mutate but ensure has not finished
- **THEN** that package’s row uses waiting presentation rather than in-flight container materialize
- **AND** GitMv packages may appear in-flight in the same panel

### Requirement: Update execution state and utilization

With indicators enabled, update apply SHALL show used/total jobs and used/total pack when space permits. During normal operation each executing operation SHALL count once and appear as RUNNING subject to folding. Stop and hold states SHALL take precedence over grant and image activity. Only compression waits SHALL hold a job. No wait SHALL hold pack. The header and rows SHALL describe the same instant, including work hidden by folding. Package totals SHALL count only package outcomes.

#### Scenario: Full jobs capacity with an idle packer
- **WHEN** two smoke steps hold both slots, three await execution
- **THEN** the summary includes `2/2 jobs | 0/1 pack` at sufficient width
- **AND** only the two smoke steps show RUNNING and the other three show WAITING with their respective reasons

#### Scenario: Compression granted
- **WHEN** a package holding the only occupied job of two acquires the exclusive packer
- **THEN** that package shows RUNNING with its actual pack action and the counts show `1/2 jobs | 1/1 pack`

#### Scenario: Shared preparation after provider settlement
- **WHEN** one execution slot prepares a batch of released consumers
- **THEN** the panel shows one RUNNING preparation row naming the provider while the consumers remain WAITING
- **AND** image preparation within that slot temporarily replaces the batch row without adding a job or changing package counts

#### Scenario: Changing prerequisites
- **WHEN** disk, dependency, repository lock, image or gate waits give way to a queue for execution
- **THEN** the row replaces the resolved reason with the remaining blocker or execution wait, preserving applicable version context
- **AND** the spinner returns only on execution and a push inheriting a grant never counts twice

#### Scenario: Compression waiter holds the second job

- **WHEN** A compresses, B waits for compression and C awaits execution with two jobs
- **THEN** the summary shows `2/2 jobs | 1/1 pack` when space permits, even when B is folded
- **AND** when visible only A shows RUNNING, B shows WAITING for compression and C shows WAITING for execution. B counts once toward used jobs and zero toward used pack
