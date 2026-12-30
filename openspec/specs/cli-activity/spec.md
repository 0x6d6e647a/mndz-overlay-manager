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

### Requirement: Step progress of long package work

With indicators enabled, long package pipelines SHALL update the current step name, completed count and total as work proceeds. This includes Go tree-lane planning in `outdated` and multi-phase work in `update` phase 1. For each `DepsAndAssets` Go version, materialization SHALL show the ordered steps of the selected build or reuse path. The total of a package's row in the apply phase SHALL count the steps of building and publishing, and no steps of the plan phase.

#### Scenario: Step total of a row in the apply phase

- **WHEN** planning has finished and apply probes for a release asset
- **THEN** the total is the full-path upper bound for the versions to materialize, without the completed planning steps
- **AND** the row may show `probing release asset` without advancing the completed count
- **AND** selecting reuse for a version reduces the total to reflect the remaining work

#### Scenario: GitMvAndManifest reaches smoke testing

- **WHEN** `GitMvAndManifest` work finishes regenerating the Manifest and md5-cache
- **THEN** the row shows a `smoke testing` step

#### Scenario: Go outdated check advances steps during planning

- **WHEN** the user runs `outdated` with indicators enabled on a `DepsAndAssets` Go package whose plan probes multiple upstream versions
- **THEN** the package row’s step progress advances through planning work (including version probes) with updating step names rather than remaining on a single static label for the whole check

#### Scenario: Full path advances through vendor and publish sub-steps

- **WHEN** indicators are enabled and apply builds and publishes a new vendor tarball for a package PV
- **THEN** the package row’s step progress advances through cloning, go mod download, compressing the tarball, regenerating the manifest, smoke testing, committing assets, pushing assets, uploading the release asset, and verifying the published asset (or equivalent short names with the same intent) rather than remaining on a single `vendoring` or `publishing assets` label for those phases
- **AND** the row may include host Go version checks under `go mod download`, hashing and sidecar writes under `committing assets`, and GitHub release creation under `uploading release asset`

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

With indicators enabled, each `DepsAndAssets` Go version that reuses a vendor asset SHALL show `reusing release assets` and `verifying vendor asset` in order, followed by Manifest regeneration. Its row SHALL NOT claim `vendoring`, `publishing assets` or any build-only step. Versions built and published by the same package SHALL show the full sequence defined in “Step progress of long package work”.

#### Scenario: Reuse statuses on progress row

- **WHEN** indicators are enabled and apply reuses an existing vendor release asset for a package PV
- **THEN** the package row’s current step or status text indicates release-asset reuse and verification rather than vendoring or publishing assets

#### Scenario: Full path shows fine-grained vendor and publish statuses

- **WHEN** indicators are enabled and apply builds and publishes a new vendor tarball for a package PV
- **THEN** the package row’s current step or status text reflects the active sub-phase among cloning, go mod download, compression, assets commit, assets push, release upload, and manifest regeneration (not a single frozen `vendoring` label for the entire build and not a single frozen `publishing assets` label for the entire publish)

### Requirement: Update plan phase multi-progress

With indicators enabled and at least one package to plan, `update` SHALL use a multi-progress panel like the one for `outdated`, with a row for every package being planned. Valid check-cache hits SHALL skip cached upstream planning or latest-version requests and still complete local adequacy checks in the row. The panel SHALL clear when planning finishes or the phase fails.

#### Scenario: Plan panel for bare update

- **WHEN** the user runs bare `update` with indicators enabled and multiple packages are selected for planning
- **THEN** a multi-progress planning panel is shown before the disk-space gate and mutate multi-progress

#### Scenario: Cache hit still shows package row

- **WHEN** indicators are enabled and a package has a valid check-cache plan hit during `update` plan
- **THEN** that package still appears in the plan multi-progress and completes without repeating the cached network plan work

### Requirement: Reliable activity panel teardown

Multi-progress and sequential step-bar hosts SHALL serialize redraw, clear, pause and resume on stderr with one exception-safe lock per panel. Each host SHALL own its panel worker and stop it on every exit from the phase. Panel failure alone SHALL NOT turn a successful phase into a command failure.

#### Scenario: Panel worker does not exit promptly

- **WHEN** the phase ends by success or exception and the worker does not exit within a brief grace period after a cooperative stop request
- **THEN** the host cancels and reaps the worker without waiting indefinitely for a completion signal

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

### Requirement: Atom-closure overlay-write wait is visible

With indicators enabled, a package blocked on an `overlay-atom-closure` provider before overlay mutation SHALL show WAITING and name that provider in the existing apply panel. This wait SHALL consume no job slot. Ceiling waits under `overlay-apply-waves` SHALL retain their existing presentation.

#### Scenario: Cargo materialization precedes an overlay write wait

- **WHEN** a Cargo package depends on a provider only for atom closure
- **THEN** its row may show language materialization running before it switches to WAITING at the blocked overlay write

#### Scenario: hk waits on usage at overlay write

- **WHEN** indicators are enabled, untargeted `update` is applying usage and hk, and hk overlay mutation is waiting because current usage PVs would not satisfy hk’s to-be-written ebuild
- **THEN** the hk row uses waiting presentation naming `dev-util/usage`
- **AND** there is not a second apply panel solely for that wait

#### Scenario: Atom-closure wait is not Graph 1 withhold of mise

- **WHEN** mise’s to-be-written ebuild is already atom-closed against on-disk usage
- **THEN** mise is not shown as waiting on `dev-util/usage` solely because usage is also in the selection

### Requirement: bun-bin Manifest wait and post-ensure commit are visible

With indicators enabled, when the image recipe emerges overlay bun-bin, `update` SHALL show bun-bin Manifest and egencache work before `docker build`. If the signed overlay commit is delayed, sequential commit progress or bun-bin’s apply row SHALL show it after the image preparation attempt. Full-path packages awaiting the image SHALL remain WAITING during preparation.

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

Aggregate headers SHALL show the phase and finished/total. From the first skip or failure until clear, a second line SHALL give the success, skip and failure counts. During update apply, append utilization to the outcome line or, before the first skip or failure, to the phase line when space permits. Before that outcome occurs the header SHALL occupy only one line when width permits.

#### Scenario: Mixed results

- **WHEN** two of seven packages have succeeded, one has skipped and one has failed
- **THEN** the header shows 4/7 finished and the second line accounts for all four outcomes

### Requirement: Readable state and action rows

During normal operation rows SHALL be grouped in RUNNING, WAITING, FAILED, SKIPPED order and alphabetized by package within each group. Each visible row SHALL show its state word, package, shared operation or smoke item, action or reason, then its compact step bar and fraction when applicable. Running rows SHALL retain the spinner. A shared image row SHALL lead its state group. Elapsed time, when shown, follows the action and any step fraction.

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
- **THEN** its action text does not widen the action column of the rows that have bars
- **AND** any spacing after its action text separates it from a visible elapsed-time value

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

With indicators enabled, update apply SHALL show used/total jobs and used/total pack when space permits. During normal operation each executing operation SHALL count once and appear as RUNNING subject to folding. Stop and hold states SHALL take precedence over package and shared activity. Only compression waits SHALL hold a job. No wait SHALL hold pack. The header and rows SHALL describe the same instant, including work hidden by folding. Package totals SHALL count only package outcomes.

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

With indicators enabled, executing and waiting update apply rows and materialize image actions SHALL show monotonic elapsed time in hours, minutes and seconds from 30 seconds onward on single-line rows when their state group's elapsed-time column fits. A change of action or wait reason SHALL restart the timer. Resizing, redrawing and detail updates within a single build SHALL preserve elapsed time.

#### Scenario: Long wait in a narrow panel
- **WHEN** a wait reaches 30 seconds, the panel narrows, then widens after a minute
- **THEN** the row first shows `00:00:30`, drops elapsed time before sacrificing action or bar space and restores the current duration on growth
- **AND** the subsequent execution begins without the previous duration

### Requirement: Aligned elapsed-time columns

RUNNING and WAITING SHALL align elapsed time independently. Each frame, the timer column SHALL start two terminal cells after the widest single-line row in its group whose timer has reached 30 seconds, including rows folded by viewport height. The entire column SHALL be hidden if any participating duration cannot fit there. Timers SHALL consume only spare space after the other fields are laid out.

#### Scenario: Running rows with mixed step progress
- **WHEN** a running image row with a step fraction and a running package row without a bar both show elapsed time
- **THEN** both timers start in the same terminal column with at least two spaces before each timer
- **AND** waiting rows align their timers independently

#### Scenario: Rows ineligible for the timer column
- **WHEN** a row's timer is under 30 seconds or its action wraps
- **THEN** the row ends without a timer or padding for the timer column
- **AND** it does not affect the timer column's position

#### Scenario: Height-only folding
- **WHEN** a shorter viewport folds the widest participating row without changing terminal width
- **THEN** the remaining visible timers keep their column

#### Scenario: A duration exceeds the space at the shared column
- **WHEN** the terminal is too narrow for the longest duration to fit at the shared column, even though a shorter row could show its timer on its own
- **THEN** the entire group's elapsed-time column is hidden and its other fields keep their layout
- **AND** widening the terminal restores the aligned timers at their current values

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
