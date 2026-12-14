# Spec Delta

## MODIFIED Requirements

### Requirement: Multi-progress for concurrent package work

With indicators enabled, concurrent outdated and update apply work SHALL show a labeled determinate package bar counting terminal jobs over all jobs. Each executing package row SHALL identify its category/package and current action with a spinner. Success removes the row. Skips and failures SHALL retain distinct non-spinning rows and reasons until clear, subject to viewport folding. Presentation SHALL preserve exit codes and apply failure policy.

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

- **WHEN** indicators are enabled and an executing package job reports a step total greater than one with a current step name
- **THEN** that package’s row includes a spinner, the package key, a determinate step progress bar, a steps done/total counter, and the current step name

#### Scenario: Single-step package row omits step bar

- **WHEN** indicators are enabled and an executing package job has at most one step (or no multi-step total)
- **THEN** that package’s row shows a spinner, the package key, and a phase or step name without a per-package step bar or steps done/total fraction

#### Scenario: Top bar counts packages not inner steps

- **WHEN** a multi-step package advances its inner step counter during multi-progress
- **THEN** the top-level done/total counter does not increase solely due to that inner step advance. It increases only when a package job reaches a terminal state

### Requirement: One update apply panel for overlay wait admission

With indicators enabled, `update` SHALL use one apply panel across all overlay admission waves. Its package total SHALL include withheld packages awaiting an outcome. A withheld row SHALL name its provider until admission or failure. Packages awaiting materialize image preparation SHALL show WAITING until it succeeds or fails. Waiting SHALL consume no job slot.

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

### Requirement: Materialize image ensure is visible in progress

With activity indicators enabled, `update` SHALL show an animated materialize image row during preparation under `ensure-materialize-image`, including the first sequential or concurrent ensure. Full-path consumers SHALL wait until ensure succeeds or fails. Consumers withheld until bun-bin's signed commit SHALL remain waiting on that provider in the same apply panel. The program SHALL NOT open another apply panel solely for that admission.

#### Scenario: t0 ensure has a step

- **WHEN** indicators are enabled and `update` must `docker build` the materialize image before admitted full-path work
- **THEN** an animated materialize image row shows the preparation action and applicable completed steps

#### Scenario: Ralph stays waiting through ensure until bun-bin commit

- **WHEN** indicators are enabled, bun-bin needs work, ralph-tui is withheld, and t0 ensure runs for hypo bun floors
- **THEN** the ralph-tui row in the same apply panel remains waiting on `dev-lang/bun-bin`
- **AND** a second apply panel is not opened solely for ensure

#### Scenario: Re-entry ensure uses waiting row status

- **WHEN** indicators are enabled and re-entry after provider settlement triggers image preparation for newly admitted consumers
- **THEN** those consumers wait on preparation while any consumer still withheld on a provider continues to name that provider
- **AND** a second apply panel is not opened solely for ensure

### Requirement: Phase and outcome summary

Aggregate headers SHALL show the phase and finished/total. From the first skip or failure until clear, a second line SHALL give the success, skip and failure counts. During update apply, append utilization to the outcome line or, before the first skip or failure, to the phase line when space permits. Before that outcome occurs the header SHALL occupy only one line when width permits.

#### Scenario: Mixed results

- **WHEN** two of seven packages have succeeded, one has skipped and one has failed
- **THEN** the header shows 4/7 finished and the second line accounts for all four outcomes

### Requirement: Readable state and action rows

During normal operation rows SHALL be grouped in RUNNING, WAITING, FAILED, SKIPPED order and alphabetized by package within each group. Each visible row SHALL show its state word, package, image or smoke item, action or reason, then its compact step bar and fraction when applicable. Running rows SHALL retain the spinner. A shared image row SHALL lead its state group. Elapsed time, when shown, follows the action and any step fraction.

#### Scenario: Color disabled during a dependency wait

- **WHEN** a consumer waits on a provider that is running with multiple steps
- **THEN** the provider's RUNNING row shows its action before its step bar and the consumer's WAITING row names the provider

## ADDED Requirements

### Requirement: Inline recovery through repeated layout changes

Multi-progress and sequential panels SHALL recover a single coherent live frame after repeated width and height changes, including changes between draws. Recovery SHALL preserve preceding output, prompts and scrollback. If prior content has become inaccessible or cannot safely be identified as panel output, the renderer SHALL leave it intact and resume within a safely owned area.

#### Scenario: Ambiguous wrapping
- **WHEN** removing a previous header after a width change could erase preceding output on a terminal that clips lines
- **THEN** the panel preserves preceding output even if a whole old header remains visible outside the safely owned area

#### Scenario: Cycle layouts under load
- **WHEN** a long diagnostic wraps during splits, zoom, restoration and repeated changes ending at the starting size, with some draws delayed
- **THEN** the settled live panel has one header, distinct rows and no obsolete continuations in the owned area
- **AND** individual rows remain distinct when copied as logical lines

#### Scenario: Height collapses and grows
- **WHEN** four panel rows below earlier output shrink to two, redraw and expand again
- **THEN** the panel removes safely identifiable obsolete rows and preserves earlier output without clearing terminal history
- **AND** it retains detailed diagnostics whenever they fit and accounts for folded rows by state

#### Scenario: Last row wraps during pause or exit
- **WHEN** a resize wraps the last row before a prompt, cancellation or normal cleanup
- **THEN** the cursor is restored and subsequent output remains readable without overwriting the prompt or preceding output
- **AND** resuming draws a fresh panel below intervening output

### Requirement: Update execution state and utilization

With indicators enabled, update apply SHALL show used and available total capacity as used/total jobs and used/total pack when space permits. During normal operation each executing operation SHALL count once and appear as RUNNING subject to folding. Stop and hold states SHALL take precedence over grant and image activity. Waiting SHALL consume neither grant. The header and rows SHALL describe the same instant, including work hidden by folding. Package totals SHALL count only package outcomes.

#### Scenario: Full jobs capacity with an idle packer
- **WHEN** two smoke steps hold both slots, ten packages await compression and three await execution
- **THEN** the summary includes `2/2 jobs | 0/1 pack` at sufficient width
- **AND** only the two smoke steps show RUNNING and the other thirteen show WAITING with their respective reasons

#### Scenario: Compression granted
- **WHEN** a package acquires the exclusive packer and one of two free job slots
- **THEN** that package shows RUNNING with its actual pack action and the counts show `1/2 jobs | 1/1 pack`

#### Scenario: Shared preparation after provider settlement
- **WHEN** one execution slot prepares a batch of released consumers
- **THEN** the panel shows one RUNNING preparation row naming the provider while the consumers remain WAITING
- **AND** image preparation within that slot temporarily replaces the batch row without adding a job or changing package counts

#### Scenario: Changing prerequisites
- **WHEN** disk, dependency, repository lock, image or gate waits give way to a queue for execution
- **THEN** the row replaces the resolved reason with the remaining blocker or execution wait, preserving applicable version context
- **AND** the spinner returns only on execution and a push inheriting a grant never counts twice

### Requirement: Suspended and successive operations

Waiting rows SHALL omit spinners, bars and fractions. Resuming the same operation SHALL restore its completed count and applicable total. Starting a distinct operation SHALL clear the previous operation's fraction. A row SHALL display only counters that describe its current work.

#### Scenario: Resume a paused pack
- **WHEN** a package at 2/9 waits for compression and later starts packing
- **THEN** its waiting row hides the bar and the executing row resumes at 2/9 until another step completes

#### Scenario: Prune follows publication
- **WHEN** a 9/9 materialization is followed by package-wide prune admission and smoke checks of retained versions
- **THEN** the wait identifies prune and omits the old fraction and version
- **AND** each version-specific check identifies the retained version and shows no stale materialization fraction

### Requirement: Elapsed time for update operations

With indicators enabled, executing and waiting update apply rows and materialize image actions SHALL show monotonic elapsed time in hours, minutes and seconds from 30 seconds onward when space permits. A change of action or wait reason SHALL restart the timer. Resizing, redrawing and detail updates within a single build SHALL preserve elapsed time.

#### Scenario: Long wait in a narrow panel
- **WHEN** a wait reaches 30 seconds, the panel narrows, then widens after a minute
- **THEN** the row first shows `00:00:30`, drops elapsed time before sacrificing action or bar space and restores the current duration on growth
- **AND** the subsequent execution begins without the previous duration

### Requirement: Materialize preparation stages and live build detail

With indicators enabled, update SHALL show materialize image preparation as an animated RUNNING row with the current action and completed steps for the applicable path. The image SHALL count once against execution capacity and never as a package. Available Docker activity SHALL refine the build description without advancing the preparation count. Missing detail SHALL leave a useful animated build status.

#### Scenario: Full build while all consumers wait
- **WHEN** inspection, base check, toolchain resolution and preparation have finished and Docker is building the image
- **THEN** the image row shows 4/6 and identifies a current build operation when available, even when all consumer rows say WAITING
- **AND** cached or concurrent Docker operations do not advance the fraction until the build succeeds, followed by recording the image

#### Scenario: Sequential, reuse and bootstrap paths
- **WHEN** update prepares an image before apply, reuses a compatible image, inspects an override or prepares a node-gyp bootstrap image
- **THEN** the row identifies the applicable image and revises totals to exclude unnecessary work without double-counting a bootstrap grant
- **AND** empty requirements produce no fictitious build

#### Scenario: Provider settlement and completion
- **WHEN** a clean provider failure permits preparation from HEAD or a dirty provider failure prevents preparation
- **THEN** only actual preparation shows RUNNING and independent work remains visible
- **AND** success, failure or cancellation removes the image activity and leaves consumers with their actual remaining waits, work or outcomes

#### Scenario: Unavailable or malformed progress
- **WHEN** Docker supplies no usable detail or progress reporting fails
- **THEN** the same build continues without a progress-driven retry and retains its exit status, diagnostics and cancellation behavior
- **AND** raw build events never appear in the panel or bypass disabled indicators
