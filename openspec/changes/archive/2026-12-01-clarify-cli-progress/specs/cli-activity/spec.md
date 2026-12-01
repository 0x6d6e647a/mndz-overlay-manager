# CLI activity delta

## MODIFIED Requirements

### Requirement: Multi-progress for concurrent package work

With indicators enabled, concurrent outdated and update apply work SHALL show a labeled determinate package bar counting terminal jobs over all jobs. Each active row SHALL identify its category/package and current action with a spinner. Success removes the row. Skips and failures SHALL retain distinct non-spinning rows and reasons until clear, subject to viewport folding. Presentation SHALL preserve exit codes and apply failure policy.

#### Scenario: Success removes package row

- **WHEN** a package job completes successfully during multi-progress
- **THEN** its spinner row disappears from the panel and the top-level package done count increases

#### Scenario: Soft-skip retains package row as skip not hard-fail

- **WHEN** a package job soft-skips during multi-progress (for example already at latest, or no work under apply soft-skip rules)
- **THEN** its row is retained until phase clear and displayed whenever the viewport budget permits
- **AND** the row uses skip or warning presentation that is distinct from hard-fail presentation when color is enabled
- **AND** the row includes a short reason

#### Scenario: Hard-fail retains package row as failure

- **WHEN** a package job hard-fails during multi-progress
- **THEN** its failure row is retained until phase clear and displayed whenever the viewport budget permits
- **AND** the row includes a short reason

#### Scenario: Panel clears before deferred output

- **WHEN** all concurrent package jobs for a phase have finished
- **THEN** the multi-progress panel is cleared and only then are queued log messages and deferred stdout lines written

#### Scenario: Multi-step package row shows step progress

- **WHEN** indicators are enabled and a package job reports a step total greater than one with a current step name
- **THEN** that package’s row includes a spinner, the package key, a determinate step progress bar, a steps done/total counter, and the current step name

#### Scenario: Single-step package row omits step bar

- **WHEN** indicators are enabled and a package job has at most one step (or no multi-step total)
- **THEN** that package’s row shows a spinner, the package key, and a phase or step name without a per-package step bar or steps done/total fraction

#### Scenario: Top bar counts packages not inner steps

- **WHEN** a multi-step package advances its inner step counter during multi-progress
- **THEN** the top-level done/total counter does not increase solely due to that inner step advance; it increases only when a package job reaches a terminal state

## ADDED Requirements

### Requirement: Completion-based progress fractions

Every progress fraction SHALL count completed units of its stated kind. Starting work or reporting an action SHALL update the description independently. Animation and concurrent stage notifications SHALL preserve worker updates.

#### Scenario: Single preflight step is underway

- **WHEN** the sole preflight check is running
- **THEN** its description is visible with zero of one steps completed

#### Scenario: Redraw overlaps a completion

- **WHEN** a worker reports completion during redraw
- **THEN** subsequent frames reflect that completion exactly once

### Requirement: Concurrent standalone smoke activity

With indicators enabled, standalone smoke SHALL show a phase bar over planned items and a row for each active item subject to viewport limits. Rows SHALL identify the atom, lane when present, and current stage. Each pass, skip or failure SHALL advance the aggregate once.

#### Scenario: Items finish out of plan order

- **WHEN** two items run concurrently and the second finishes first after several stage changes
- **THEN** each active item's stage is independently visible while it runs and the aggregate advances once when the second finishes

### Requirement: Phase and outcome summary

Aggregate headers SHALL show the phase and finished/total. From the first skip or failure until clear, a second line SHALL give the success, skip and failure counts. Before that outcome occurs the header SHALL occupy only one line when width permits.

#### Scenario: Mixed results

- **WHEN** two of seven packages have succeeded, one has skipped and one has failed
- **THEN** the header shows 4/7 finished and the second line accounts for all four outcomes

### Requirement: Readable state and action rows

Rows SHALL be grouped in RUNNING, WAITING, FAILED, SKIPPED order and alphabetized by package within each group. Each visible row SHALL show its state word, package or smoke item, action or reason, then its compact step bar and fraction when applicable. Running rows SHALL retain the spinner.

#### Scenario: Color disabled during a dependency wait

- **WHEN** a consumer waits on a provider that is running with multiple steps
- **THEN** the provider's RUNNING row shows its action before its step bar and the consumer's WAITING row names the provider

### Requirement: Terminal viewport and diagnostic retention

The panel SHALL shorten bars before wrapping text onto indented continuation lines. Redraw, resize, pause and clear SHALL account for physical terminal rows. The panel SHALL fit the available height, folding skipped rows first and indicating hidden counts by state. Every skip and failure reason SHALL be available in full after clear.

#### Scenario: Long provider on a narrow terminal

- **WHEN** the provider reason fits only on continuation lines and the panel subsequently shrinks
- **THEN** the full provider can be read when height permits and the next redraw clears the obsolete lines

#### Scenario: Retained skips exceed terminal height

- **WHEN** retained skips would displace active rows in a short terminal
- **THEN** active rows take priority and the footer gives the hidden skip count
- **AND** after clear the operator can read each skipped item's full reason

#### Scenario: Resize while failures are folded

- **WHEN** a resize forces failure rows to fold as well as skips
- **THEN** the new frame accounts for both hidden states and clears the old band
- **AND** each failed item and full reason are available after clear
