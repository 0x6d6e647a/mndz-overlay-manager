# cli-activity Specification

## Purpose

Interactive progress/spinner UI for long-running command work: TTY/flag gating, multi-progress and sequential step bars, log queuing during indicators, and shared presentation rules.

## Requirements

### Requirement: Activity indicators on stderr only

When activity indicators are enabled, the program SHALL render progress bars, spinners, and related chrome exclusively on standard error. Standard output SHALL NOT receive indicator frames or cursor-control sequences.

#### Scenario: Indicator output is on stderr

- **WHEN** the user runs `outdated` or `update` on a TTY with progress enabled
- **THEN** animated indicator content is written to stderr and not to stdout

### Requirement: Indicator enablement gate

Activity indicators SHALL be enabled only when standard error is a terminal and the global `--no-progress` flag is not set. When indicators are disabled, the program SHALL perform the same functional work without rendering a progress panel.

#### Scenario: Non-TTY disables indicators

- **WHEN** stderr is not a terminal (for example when piped)
- **THEN** the program does not render progress bars or spinners

#### Scenario: --no-progress disables indicators

- **WHEN** the user passes `--no-progress`
- **THEN** the program does not render progress bars or spinners even if stderr is a terminal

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

### Requirement: In-place multi-line panel redraw

When activity indicators are enabled, multi-progress and sequential step-bar panels SHALL redraw in place on standard error. The owned band SHALL match the frame’s physical terminal rows. Redraw and clear SHALL remove obsolete rows from the visible band while preserving preceding output. At fixed terminal dimensions, changes in panel height SHALL NOT accumulate intermediate frames in scrollback.

#### Scenario: Shrinking multi-progress does not stack top bars

- **WHEN** the user runs `outdated` with indicators enabled and concurrent package jobs complete over time so that package rows disappear and the top-level done/total advances
- **THEN** the top-level progress bar updates in place without leaving a trail of previous `done/total` indicator lines stacked above the live panel

#### Scenario: Panel clear removes the full live band

- **WHEN** a multi-progress or step-bar panel ends (phase complete, pause for interactive UI, or teardown)
- **THEN** the program clears the entire owned panel band so that deferred logs and machine stdout are not preceded by leftover intermediate indicator frames from that panel session

#### Scenario: Growing then shrinking panel stays aligned

- **WHEN** indicators are enabled and the number of in-flight package rows increases and later decreases within one multi-progress phase
- **THEN** each redraw replaces the previous panel content in place and intermediate frames do not accumulate as permanent stderr lines

### Requirement: Flicker-free panel frames

When activity indicators are enabled, each redraw of a multi-progress or sequential step-bar panel SHALL reach standard error as one atomic frame: delivered in a single write, and bracketed by synchronized-update markers so a supporting terminal presents it whole. Terminals that do not support synchronized updates SHALL be unaffected by the markers.

#### Scenario: A frame is one write

- **WHEN** indicators are enabled and a panel redraws a multi-row frame
- **THEN** the whole frame, including cursor movement and line erasure, is delivered to standard error in one write rather than character by character

#### Scenario: Frame is bracketed by synchronized-update markers

- **WHEN** a panel redraws
- **THEN** the frame begins with the synchronized-update begin marker and ends with the end marker, so no partially drawn frame is presented on a terminal that honors them

#### Scenario: Unsupported terminal ignores the markers

- **WHEN** the terminal does not implement synchronized updates
- **THEN** the panel renders and updates in place exactly as without the markers, with no stray visible characters

### Requirement: Cursor hidden while panel is live

While a multi-progress or sequential step-bar panel is drawing, the terminal cursor SHALL be hidden so redraw cursor movement is not visible. The cursor SHALL be shown again whenever the panel clears its band: phase end, pause for interactive UI, and teardown. Panel teardown on an exception path SHALL restore the cursor even if the panel owned no rows at that moment.

#### Scenario: Cursor does not travel across the panel

- **WHEN** indicators are enabled and a panel redraws repeatedly in a focused terminal
- **THEN** the cursor is hidden for the duration of each frame and is not drawn moving across the panel rows

#### Scenario: Cursor visible during interactive prompt

- **WHEN** the active panel is paused for an interactive prompt such as GPG unlock or SSH passphrase entry
- **THEN** the cursor is visible while the operator types, and the panel hides it again when it resumes drawing

#### Scenario: Cursor restored after normal completion

- **WHEN** a panel's phase completes and the panel clears
- **THEN** the cursor is visible at the terminal prompt or subsequent output

#### Scenario: Cursor restored when the phase body throws

- **WHEN** indicators are enabled and the phase body throws or the process receives SIGINT or SIGTERM during a live panel
- **THEN** panel teardown shows the cursor before the exception propagates, even if no frame had been drawn since the last clear

#### Scenario: No cursor sequences when indicators are off

- **WHEN** indicators are disabled by `--no-progress` or because standard error is not a terminal
- **THEN** no cursor-visibility or synchronized-update sequences are written

### Requirement: Step telemetry for long package pipelines

When indicators are enabled, long multi-step package pipelines (including Go tree-lane planning during `outdated` and multi-phase work during `update` phase 1) SHALL update the package row’s step total, step completion count, and current step name as work proceeds so the row reflects real progress rather than a single frozen phase label for the entire job.

For `DepsAndAssets` Go **materialize** work during `update` phase 1, when indicators are enabled the package row SHALL advance discrete steps for the chosen path rather than a single frozen `vendoring` or `publishing assets` label spanning multiple long subprocesses.

Full path (new vendor tarball build and publish) SHALL advance through these step names in order (or equivalent short phrases containing the same intent): `cloning upstream`, `go mod download`, `compressing tarball`, `regenerating manifest`, `smoke testing`, `committing assets`, `pushing assets`, `uploading release asset`, `verifying published asset`. Host Go version gating MAY run under the `go mod download` step without a separate step. Hashing and sidecar writes MAY run under `committing assets`. Creating the GitHub release MAY run under `uploading release asset`.

Reuse path (existing release vendor asset) SHALL advance through: `reusing release assets`, `verifying vendor asset`, `regenerating manifest`, `smoke testing`, and SHALL NOT claim `vendoring`, `publishing assets`, `cloning upstream`, `go mod download`, `compressing tarball`, `committing assets`, `pushing assets`, `uploading release asset`, or `verifying published asset` for that PV’s reuse work.

`GitMvAndManifest` work SHALL show a `smoke testing` step after its Manifest and md5-cache regeneration.

Before path selection, the package row MAY show a non-advancing status indicating release-asset probe (for example `probing release asset`) without counting as a completed materialize step. Per-package step totals SHALL account for planning steps already completed and for remaining materialize work using a full-path upper bound that is revised when a PV takes the reuse path so the step bar remains consistent.

#### Scenario: Go outdated check advances steps during planning

- **WHEN** the user runs `outdated` with indicators enabled on a `DepsAndAssets` Go package whose plan probes multiple upstream versions
- **THEN** the package row’s step progress advances through planning work (including version probes) with updating step names rather than remaining on a single static label for the whole check

#### Scenario: Full path advances through vendor and publish sub-steps

- **WHEN** indicators are enabled and apply builds and publishes a new vendor tarball for a package PV
- **THEN** the package row’s step progress advances through cloning, go mod download, compressing the tarball, regenerating the manifest, smoke testing, committing assets, pushing assets, uploading the release asset, and verifying the published asset (or equivalent short names with the same intent) rather than remaining on a single `vendoring` or `publishing assets` label for those phases

#### Scenario: Reuse path advances through reuse sub-steps only

- **WHEN** indicators are enabled and apply reuses an existing vendor release asset for a package PV
- **THEN** the package row’s step progress advances through reusing the release asset, verifying the vendor asset, regenerating the manifest, and smoke testing, and does not show full-path vendoring or publishing step names for that PV

### Requirement: Sequential step bars for preflight and commits

When indicators are enabled, `update` preflight SHALL show a sequential determinate progress bar with done/total and a description of the current preflight step, clearing when preflight completes. When indicators are enabled, the sequential signed-commit phase SHALL show a sequential determinate progress bar with done/total and the current package being committed, clearing when commits complete. These phases SHALL NOT use multi-row package spinners.

#### Scenario: Preflight bar clears

- **WHEN** update preflight runs with indicators enabled and completes successfully
- **THEN** a step progress bar is shown during preflight and is cleared afterward

#### Scenario: Commit bar only

- **WHEN** update is committing multiple successful packages with indicators enabled
- **THEN** a single sequential progress bar is shown (not a multi-spinner panel) and is cleared after commits finish

### Requirement: Deferred logs during active indicators

While an activity indicator panel is active, the program SHALL NOT write persistent co-log messages to stderr immediately. Such messages SHALL be queued and emitted in order after the panel is cleared. Compact failure or warning text on the indicator row itself is allowed during the panel. Stop notices are the one exception (see "Stop notices are written right away").

#### Scenario: Warning appears after clear

- **WHEN** a package is unconfigured during an indicated `outdated` run
- **THEN** the full warning log line is written to stderr only after the multi-progress panel is cleared

### Requirement: In-process multi-line progress presentation

Activity indicators SHALL be rendered in-process as multi-line terminal progress presentation (progress bars, spinners, and inline multi-row updates) on standard error when enabled. The program SHALL NOT require a particular third-party library name in product requirements; log severity formatting remains independent of the progress renderer.

#### Scenario: Progress uses multi-line stderr presentation

- **WHEN** indicators are enabled for package work
- **THEN** the progress presentation is multi-line terminal chrome on stderr (bars, spinners, or equivalent inline layout) and is not written to stdout

### Requirement: Reuse path progress status strings

When indicators are enabled and a `DepsAndAssets` Go package PV is materialized via the **reuse** path (existing release vendor asset), the multi-progress package row SHALL use status or step names that reflect reuse and verification (phrases containing `reusing release assets` and `verifying vendor asset`, then Manifest regeneration) and SHALL NOT claim `vendoring` or `publishing assets` for that PV’s reuse work. When the same package uses the full vendor+publish path for a PV, the package row SHALL use the finer full-path step names defined under step telemetry for long package pipelines (clone, go mod download, compress, commit assets, push assets, upload release asset, regenerating manifest) rather than only coarse `vendoring` / `publishing assets` labels for the long work.

#### Scenario: Reuse statuses on progress row

- **WHEN** indicators are enabled and apply reuses an existing vendor release asset for a package PV
- **THEN** the package row’s current step or status text indicates release-asset reuse and verification rather than vendoring or publishing assets

#### Scenario: Full path shows fine-grained vendor and publish statuses

- **WHEN** indicators are enabled and apply builds and publishes a new vendor tarball for a package PV
- **THEN** the package row’s current step or status text reflects the active sub-phase among cloning, go mod download, compression, assets commit, assets push, release upload, and manifest regeneration (not a single frozen `vendoring` label for the entire build and not a single frozen `publishing assets` label for the entire publish)

### Requirement: Update plan phase multi-progress

When activity indicators are enabled, the `update` plan phase SHALL show a multi-progress panel for concurrent per-package planning (same presentation family as `outdated` package checks), with package rows for the selected set (or the packages being planned). Valid check-cache hits SHALL skip upstream plan or latest network sub-steps for that package but SHALL still complete the row (including local adequacy work) rather than omitting the package from the panel solely because of a cache hit. The plan panel SHALL clear when the plan phase finishes or fails hard at spine level. The plan phase SHALL NOT use only a sequential single-step bar as the sole presentation for per-package planning when indicators are enabled and more than zero packages are planned.

#### Scenario: Plan panel for bare update

- **WHEN** the user runs bare `update` with indicators enabled and multiple packages are selected for planning
- **THEN** a multi-progress planning panel is shown before the disk-space gate and mutate multi-progress

#### Scenario: Cache hit still shows package row

- **WHEN** indicators are enabled and a package has a valid check-cache plan hit during `update` plan
- **THEN** that package still appears in the plan multi-progress and completes without repeating the cached network plan work

### Requirement: Reliable activity panel teardown

When activity indicators are enabled, multi-progress and sequential step-bar hosts SHALL use an exception-safe mutual exclusion mechanism for all redraw, clear, pause, and resume critical sections that update the panel on standard error, so a throw during those sections cannot leave the panel lock permanently acquired.

Panel lifetime SHALL be structured (parent-owned background work), not fire-and-forget work whose completion is signaled only by a one-shot empty completion signal that the panel may never fill. After the phase body finishes (successfully or by exception), the host SHALL request cooperative stop of the panel, wait briefly for the panel to exit, and if the panel has not exited SHALL cancel the panel work and reap it so that host teardown cannot block indefinitely on progress-internal synchronization.

Panel chrome is best-effort: if the panel fails or is cancelled after the phase body has completed successfully, the program SHALL still complete the phase teardown path (including clearing the owned panel band when possible and flushing deferred logs) and SHALL NOT treat panel failure alone as a command failure for that successful body.

#### Scenario: Redraw failure does not hang the host

- **WHEN** indicators are enabled and a multi-progress or step-bar panel is active and redraw or clear throws during a locked panel update
- **THEN** the progress host still returns from the panel scope within a short bound after the phase body finishes (or after the body is abandoned), rather than blocking indefinitely on progress-internal synchronization

#### Scenario: Phase body exception still tears down the panel

- **WHEN** indicators are enabled and the phase body under multi-progress or step-bar throws
- **THEN** the exception propagates to the caller and the panel is stopped (cooperatively or by cancel-after-grace) without leaving the process blocked indefinitely on progress-internal synchronization

#### Scenario: Successful body ignores panel failure

- **WHEN** indicators are enabled and the phase body completes successfully but the panel worker fails or is cancelled during teardown
- **THEN** the host still finishes teardown (panel band cleared when possible, deferred logs flushed) and returns the body’s success result without failing solely because of the panel

#### Scenario: Pause and resume use the same safe mutex

- **WHEN** indicators are enabled and the active panel is paused or resumed (for example for interactive GPG unlock)
- **THEN** pause/resume critical sections use the same exception-safe panel lock as redraw so a throw during pause clear or resume cannot permanently acquire that lock

### Requirement: One update apply panel for overlay wait admission

When activity indicators are enabled, `update` mutate SHALL use a **single** multi-progress panel for package apply (the existing apply phase label such as `Updating packages`), not a second apply panel per overlay wait-edge wave. Packages withheld on an overlay wait-edge provider SHALL appear in that panel in a **waiting** presentation (not in-flight mutate, not hard-fail, not soft-skip) until they are admitted or hard-fail without admit; the waiting row SHALL name the provider (for example waiting on `dev-lang/bun-bin`). Packages waiting on materialize image ensure SHALL likewise use waiting presentation in that panel until ensure succeeds or fails. Waiting SHALL NOT occupy a package job slot. When a withheld package is admitted, its row SHALL become an ordinary in-flight mutate row in the same panel. The top-level done/total count SHALL include withheld packages that will still need a terminal outcome in this apply panel so the panel is not treated as complete while consumers remain waiting. Independents and providers that are already admitted MAY run concurrently in that same panel under `--jobs`.

#### Scenario: Ralph waits in the same panel as bun-bin

- **WHEN** indicators are enabled, bun-bin needs work, and ralph-tui is withheld
- **THEN** the apply multi-progress panel shows bun-bin as in-flight (or completed) and ralph-tui as waiting on `dev-lang/bun-bin`
- **AND** there is not a second apply panel opened solely because ralph-tui was withheld

#### Scenario: Waiting is not hard-fail presentation

- **WHEN** ralph-tui is waiting on bun-bin
- **THEN** the ralph-tui row does not use hard-fail presentation solely because it has not been admitted yet

#### Scenario: Full-path waits on ensure in the same panel

- **WHEN** indicators are enabled, a full-path Go package is admitted for mutate but ensure has not finished
- **THEN** that package’s row uses waiting presentation rather than in-flight container materialize
- **AND** GitMv packages may appear in-flight in the same panel

### Requirement: Atom-closure overlay-write wait is visible

When activity indicators are enabled and a package is waiting for an overlay-internal atom-closure provider before overlay mutation, as specified by `overlay-atom-closure`, the apply multi-progress row for that package SHALL use waiting presentation naming the provider. That wait SHALL NOT occupy a package job slot. The program SHALL NOT open a second apply panel solely for this wait. Ceiling wait-edge withhold presentation specified for `overlay-apply-waves` SHALL remain unchanged: a Cargo package waiting only on atom closure MAY already be in-flight for language materialize, then show waiting when blocked on overlay write.

#### Scenario: hk waits on usage at overlay write

- **WHEN** indicators are enabled, untargeted `update` is applying usage and hk, and hk overlay mutation is waiting because current usage PVs would not satisfy hk’s to-be-written ebuild
- **THEN** the hk row uses waiting presentation naming `dev-util/usage`
- **AND** there is not a second apply panel solely for that wait

#### Scenario: Atom-closure wait is not Graph 1 withhold of mise

- **WHEN** mise’s to-be-written ebuild is already atom-closed against on-disk usage
- **THEN** mise is not shown as waiting on `dev-util/usage` solely because usage is also in the selection

### Requirement: bun-bin Manifest wait and post-ensure commit are visible

When activity indicators are enabled and `update` will `docker build` a recipe that emerges overlay bun-bin, the program SHALL show bun-bin file work (`ebuild … manifest` / egencache) so that wait is not indistinguishable from a hung ensure. When bun-bin’s signed overlay commit is delayed until ensure finishes, the sequential commit progress (or bun-bin’s apply row) SHALL indicate that commit after the ensure attempt. Full-path packages waiting on ensure SHALL keep waiting presentation as already specified.

#### Scenario: bun-bin manifest is a visible status

- **WHEN** indicators are enabled, bun-bin needs GitMv work, and ensure will emerge overlay bun-bin
- **THEN** bun-bin’s apply row (or a sequential step) indicates Manifest regeneration before `docker build` starts

#### Scenario: bun-bin commit after ensure is visible

- **WHEN** indicators are enabled, ensure has finished, and bun-bin still needs its signed overlay commit
- **THEN** progress indicates bun-bin is being committed
- **AND** withheld ralph-tui remains in waiting presentation until that commit exists

### Requirement: qlot Manifest wait is visible

When activity indicators are enabled and `update` will `docker build` a recipe that emerges overlay qlot, and overlay qlot needs `GitMvAndManifest` file work, the program SHALL show qlot Manifest / egencache work so that wait is not indistinguishable from a hung ensure. The program SHALL NOT show Autolith (or other packages) as waiting on `dev-lisp/qlot`.

#### Scenario: qlot manifest is a visible status

- **WHEN** indicators are enabled, qlot needs GitMv work, and ensure will emerge overlay qlot
- **THEN** qlot’s apply row (or a sequential step) indicates Manifest regeneration before `docker build` starts
- **AND** Autolith is not shown as waiting on `dev-lisp/qlot`

### Requirement: node-gyp Manifest wait is visible

When activity indicators are enabled and `update` will `docker build` a recipe that emerges overlay node-gyp, and overlay node-gyp needs overlay file work (`ebuild … manifest` / egencache) before that build, the program SHALL show that work so the wait is not indistinguishable from a hung ensure. The program SHALL NOT show opencode, ralph-tui, or other packages as waiting on `dev-build/node-gyp`.

#### Scenario: node-gyp manifest is a visible status

- **WHEN** indicators are enabled, node-gyp needs overlay file work, and ensure will emerge overlay node-gyp
- **THEN** node-gyp’s apply row (or a sequential step) indicates Manifest regeneration before `docker build` starts
- **AND** opencode is not shown as waiting on `dev-build/node-gyp`

### Requirement: Materialize image ensure is visible in progress

When activity indicators are enabled and `update` ensures the materialize image as specified by `ensure-materialize-image`, the program SHALL show that work so a long `docker build` is not indistinguishable from a hung apply panel. At the first ensure in the run (t0 full-path), a sequential step (or equivalent) SHALL indicate ensuring the materialize image. When consumers remain withheld until bun-bin’s signed commit after that ensure, their rows SHALL stay in waiting presentation naming the provider; the program SHALL NOT open a second apply panel solely for that admit. Full-path packages waiting on ensure SHALL use waiting presentation, not hard-fail, until ensure succeeds or fails.

#### Scenario: t0 ensure has a step

- **WHEN** indicators are enabled and `update` must `docker build` the materialize image before admitted full-path work
- **THEN** a sequential step (or equivalent) indicates ensuring the materialize image

#### Scenario: Ralph stays waiting through ensure until bun-bin commit

- **WHEN** indicators are enabled, bun-bin needs work, ralph-tui is withheld, and t0 ensure runs for hypo bun floors
- **THEN** the ralph-tui row in the same apply panel remains waiting on `dev-lang/bun-bin`
- **AND** a second apply panel is not opened solely for ensure

#### Scenario: Re-entry ensure uses waiting row status

- **WHEN** indicators are enabled, ralph-tui is waiting after bun-bin file work, and t0 ensure runs for hypo bun floors
- **THEN** the ralph-tui row in the same apply panel remains waiting on `dev-lang/bun-bin` (or indicates ensuring the image)
- **AND** a second apply panel is not opened solely for ensure

### Requirement: Gate waits are visible

When indicators are enabled, a gate waiting for an execution slot SHALL show a status naming that wait. A unit waiting at its gate for an overlay dependency SHALL show a status naming the dependency. During a gated run the row SHALL name the lane label of the run in progress when the run has one.

#### Scenario: Waiting on a dependency

- **WHEN** `codex-acp` waits at its gate for `dev-util/codex`
- **THEN** its package row shows a status naming `dev-util/codex`

#### Scenario: Lane run in progress

- **WHEN** the tilde-lane gated run of `dev-util/beads-1.3.5` is active
- **THEN** the beads row's status includes `dev-lang/go ~amd64`

### Requirement: Overlay push is visible in the commit progress

When indicators are enabled, the sequential commit progress bar SHALL show the overlay push of each unit as part of that unit's commit step, naming the package while the push is in progress.

#### Scenario: Push in progress

- **WHEN** the overlay push for `dev-util/hk` is in progress
- **THEN** the commit progress bar names `dev-util/hk`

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

### Requirement: Aligned columns within a state group

Within each state group of a multi-row panel, rows SHALL align the package or smoke-item column so the action or reason text starts at one column. Rows in the group that show a step bar SHALL also align the action column so their bars and fractions start at one column. Rows without a bar SHALL carry no trailing padding. Groups SHALL align independently of each other.

#### Scenario: Running rows with the same action

- **WHEN** several RUNNING rows show the same action and step bar but their package names differ in length
- **THEN** each row's action starts at the same column and the bars line up
- **AND** the SKIPPED rows below align their own keys without regard to the RUNNING rows' spinner prefix

#### Scenario: Running rows with different actions

- **WHEN** two RUNNING rows with step bars show different actions
- **THEN** the shorter action is padded so both step bars start at the same column

#### Scenario: Row without a bar in a group

- **WHEN** a RUNNING row has no step bar while other RUNNING rows do
- **THEN** its action text is not padded and does not widen the action column of the rows that have bars

#### Scenario: Wide characters

- **WHEN** a package name contains double-width or combining characters
- **THEN** columns align by displayed terminal width, not character count

### Requirement: Column widths follow the current group

Column widths SHALL be the widest value among the rows currently in the group, including rows the viewport folds. They SHALL be recomputed for every frame and SHALL NOT remember a wider value from an earlier frame.

#### Scenario: Widest row finishes

- **WHEN** the widest RUNNING row completes
- **THEN** the next frame aligns the remaining RUNNING rows to the new widest value

#### Scenario: Folded rows keep the layout

- **WHEN** a short viewport folds some SKIPPED rows into the hidden-count footer
- **THEN** the visible SKIPPED rows keep the widths computed from the whole group

### Requirement: Alignment yields to single-line fit

A group SHALL use aligned columns with at least two spaces between state, package or smoke item, and action or reason when no row that fits on one line in the unaligned single-space layout would wrap. Otherwise the group SHALL use the unaligned single-space layout. Alignment SHALL NOT shorten bars below, or wrap text sooner than, the unaligned layout.

#### Scenario: Terminal too narrow for padded keys

- **WHEN** padding the widest key or using the two-space gaps would force a row onto continuation lines that would otherwise fit on one line
- **THEN** that group renders with single-space separation and the usual bar shortening

#### Scenario: Terminal wide enough

- **WHEN** the padded rows all fit on one line
- **THEN** the group renders aligned with at least two spaces between its text columns and its bars have the same width
- **AND** each step bar and its fraction retain their single-space separation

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

### Requirement: Update apply rows identify the current version

When an update apply row reports a step or wait tied to one exact ebuild version, its package column SHALL show `category/package-version`. For package-wide work, work spanning multiple versions, or work with no selected version, it SHALL show `category/package`.

#### Scenario: One version through apply

- **WHEN** materialize, a gate slot wait, smoke testing, or publication is for a specific version of a package
- **THEN** the row identifies that version in the package column through those stages

#### Scenario: Prune runs test different retained versions

- **WHEN** a prune gate advances from one retained ebuild to another
- **THEN** the package column identifies the version of the current smoke run
- **AND** package-wide prune work uses the unversioned package label

### Requirement: Update smoke gate actions show type and stage

A gated smoke action in update apply SHALL use `<type> smoke testing: <stage>` when the stage is known and `<type> smoke testing` otherwise. The action SHALL append the run's lane label when present. The package identity SHALL appear in the package column.

#### Scenario: Prefix dependencies on a runtime lane

- **WHEN** a prefix smoke run reports the dependencies stage on the Rust amd64 lane
- **THEN** its action reads `prefix smoke testing: dependencies (dev-lang/rust|rust-bin amd64)`

#### Scenario: Native smoke starts without a lane

- **WHEN** a native run with no lane starts before reporting a stage
- **THEN** its action reads `native smoke testing`

### Requirement: Panel stops after a terminal hangup

After the terminal hangs up, the activity panel SHALL stop drawing and SHALL write no frames or terminal control sequences, so output kept after the hangup contains only messages.

#### Scenario: Terminal closes while the panel is live

- **WHEN** the terminal closes while the `update` apply panel is drawing
- **THEN** `hangup.log` for that run contains no panel frames and no cursor or screen control sequences

### Requirement: Panel header shows the run stopping

When `update` starts stopping during package work while the apply panel is drawing, the panel header SHALL say the run is stopping and what another press does. After a second press it SHALL say that cleanup is being skipped. When the run has been stopping for more than 10 seconds, the panel SHALL show the shutdown step it is waiting on and that step's age.

#### Scenario: Header after Ctrl-C

- **WHEN** the operator presses Ctrl-C while the `update` apply panel is drawing
- **THEN** the panel header says the run is stopping and that another press skips cleanup

#### Scenario: Waiting step shown on a slow stop

- **WHEN** the panel is in its stopping state and a container removal has run for 12 seconds
- **THEN** the panel shows that it is waiting on that container's removal and for how long

### Requirement: Panel rows show stop progress

While the run is stopping, each row that was running SHALL show `stopping` until its work has ended, then `holding` while its overlay changes are held, then a retained `held` row with reason `interrupted`. A row that was waiting and never started SHALL show that it was not started. No row SHALL keep a spinner for work that has stopped.

#### Scenario: Rows change after Ctrl-C

- **WHEN** the operator presses Ctrl-C while `dev-util/grok-bot-bin` is smoke testing and `dev-util/ralph` is waiting on `dev-util/bun-bin`
- **THEN** the `dev-util/grok-bot-bin` row shows `stopping`, then `holding`, then a retained `held` row
- **AND** the `dev-util/ralph` row shows that it was not started

### Requirement: Stop notices are written right away

A stop notice is the line printed for each Ctrl-C, SIGTERM or hangup during `update`'s package work. It SHALL be written to standard error right away, even while a panel is active. It SHALL be written above the panel without corrupting the panel frame, and SHALL remain in the terminal after the panel clears.

#### Scenario: Stop notice appears while the panel draws

- **WHEN** the operator presses Ctrl-C while the `update` apply panel is drawing
- **THEN** the stop notice appears on standard error before the panel clears
- **AND** the errors naming the held entries appear after the panel clears
