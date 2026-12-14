# Design

## Context

In run `20261212T140333-0800-2546553.3141`, ten pack waits and three execution waits overlapped two smoke jobs. The longest of those execution waits exceeded eight hours. The visual error followed from treating a started package as executing until its terminal outcome. Separately, a completed 9/9 bar persisted into opencode's prune gate. See proposal.md for the operator impact.

The baseline at `2e67628` separates slot ownership in `CLI.Jobs` from job descriptions in `CLI.Progress`. The shared image action in `Update.Spine` relabels waiting packages. The sequential path has a single static step. The existing image, concurrency and run-metrics contracts remain authoritative.

## Goals / Non-Goals

**Goals**

- Derive a consistent view of execution, progress and elapsed time without making work depend on a live renderer.
- Recover an inline panel across repeated resizes while preserving the user's terminal history.
- Reuse existing progress hosts, version handling, process measurement and cancellation.

**Non-Goals**

No queue policy, slot limits, provider settlement, smoke semantics, package selection, CLI options or persisted metrics changes. Keep GitMvAndManifest and DepsAndAssets behavior across Go, Npm, Bun, Cargo, Sbcl, Uv and Pdm. Scheduling fairness remains a separate investigation.

## Decisions

### 1. Recover inline output conservatively (Q1, Q2)

Keep the shared multi and sequential draw path in `CLI.Progress`. In isolated tmux 3.8 experiments a trailing erase left independently painted rows joined after narrowing and widening. Full-line erase before painting separated them. Starting at column zero of the last row lost the final wrapped segment. Anchoring at content end followed it in the tested sequence. A separate blank anchor costs a row in a one-line terminal.

Start with a bounded recovery experiment. Exercise full-row erasure and an end-of-content anchor including right-margin pending wrap, wide characters, surplus-line cleanup and the cursor position after moving back. Compare expected physical rows against captures including history. Reproduce a four-row panel shrinking to two, repainting, then growing to eight. Full erasure alone left the old header above the live panel. Record which rows can still be identified safely. Reject strategies that can erase a preceding sentinel or clear history.

Track the last successful frame's unstyled cell layout and cursor anchor. Sample stderr dimensions under the draw lock for redraw, pause and cleanup. Investigate a coalescing resize generation (e.g. SIGWINCH) to invalidate even a same-size snapshot after a burst. Preserve existing handlers and restore any installed hooks. Signal handling only marks invalidation. Recheck after writes and recover at the next draw if another change intervenes. Avoid assuming every terminal reflows or that signals count individual transitions.

Choose the best safe recovery from the experiment. On uncertain ownership, relinquish inaccessible rows and establish a fresh band below ambiguous content. Never reach blindly into preceding output. Recover identifiable stale rows on growth. Retain the single synchronized frame write, cursor restoration, serialized prompt pause and resume, bounded teardown and normal animation cadence. Full-screen switching and terminal-specific production commands would change user context.

### 2. Observe execution at the grant boundary (Q3, Q4)

Use a typed display identity for a package, a shared consumer batch or an image and associate it with the logical operation requesting a grant. Keep package lifecycle, action/counters and current wait or grant separate. Thread IDs alone lose identity across inherited push work. Avoid synthetic package keys, string matching on descriptions and deriving utilization by counting visible rows.

Read a consistent snapshot of scheduler state and presentation state for each update frame. Prefer projecting ready-pool state and transactional display metadata together, with owner changes published alongside grant transitions. Perform formatting, clock reads, metrics and terminal IO outside scheduler transactions. Keep the no-progress path inert. Preserve existing step spans without generating a new span for a redraw.

- In `CLI.Jobs`, observe queue, grant, suspension, requeue, pack acquisition/release and final removal including exceptions. Count running grants once, with pack usage a subset. A push inherits the commit grant. The packer's release can return to ordinary execution.
- Carry precise reasons from `Update.Apply`, disk admission, atom closure, gate and lock waits. During joint admission say “waiting to compress tarball” or “waiting to pack crates” even when the packer is idle. Replace a resolved blocker with the actual next wait. Never infer free space merely from a wakeup.
- Preserve withheld provider names and delayed bun-bin commits. Clear image waits when that prerequisite resolves. Keep queue transitions distinct from success, failure and skip. Use the existing package outcome count independently of the resource summary.

When a provider releases several consumers, the scheduler grants one slot to reclassify the batch. Show one temporary preparation row naming the provider while the individual consumers wait. If this grant enters materialize image ensure, replace the batch row with the image row for that scope and restore the batch on return. Neither row contributes a package outcome. Keep the display owner separate from the key used for package exclusion.

### 3. Preserve the right counters and time (Q4, Q5, Q8)

Retain action, exact version where applicable, completed count and revised total across suspension. A destructive replacement of an active job with only a wait string would lose this information. Begin a new operation explicitly for prune, repeated gates and other work outside a completed sequence. Preserve legitimate aggregate planning and multi-version totals. A package-wide prune has no version until a specific retained version is checked.

Use an injectable monotonic clock and transition timestamps. Show HH:MM:SS at 30 seconds, with unbounded hours. Reset on a meaningful action or blocker change. Ignore redraws, repeated status notifications, Docker detail churn and viewport changes. Drop durations first on narrow displays. Retain column alignment, running-first ordering, existing folding and full diagnostics after clear. Preserve the one-line pre-outcome header where it fits. For example, after a failure:

```
Updating packages 17/23 [#######---]
8 succeeded 0 skipped 9 failed | 2/2 jobs | 0/1 pack
```

### 4. Give image work a scoped row (Q6, Q7)

Use one scoped activity per actual ensure in sequential pre-apply, concurrent, re-entry and bootstrap paths. Reuse the existing host where active. The bootstrap image temporarily represents the node-gyp grant. Restore the package on handoff. Shared work counts once even with zero consumers visible. No image outcome changes package totals. Clean failure can still lead to a HEAD build. Dirty failure before preparation produces no running image. Always end activity on return, error or cancellation.

In `Update.Materialize.Ensure`, report inspection, base check, resolution, disk/recipe preparation, Docker build and recording. Advance after successful completion. Revise the total on reuse and override inspection, omit empty work and keep the fraction at 4/6 during a full build. Avoid counting variable and concurrent Docker vertices as preparation steps.

### 5. Observe Docker without changing outcomes (Q6)

Local Docker help lists structured progress. Verify actual event shape and failure output with captured fixtures or an isolated minimal build before selecting the decoder. Prefer structured output when supported and safe. Determine support before the single build. Retain ordinary execution with generic activity if unavailable. Extend the existing command boundary with an optional observer through `Update.Process` and `Metrics.Process`. Preserve the timed wrapper, process tree cleanup, stream draining, byte accounting and actionable diagnostics.

Bound parsing buffers and coalesce updates. Track active operations by ID, retire cached/completed vertices and select a deterministic active description. Prefer known recipe operation names or package atoms. Do not display raw command lines, secrets, control bytes or output logs. Invalid, fragmented or absent events must never stall pipes or trigger a second build. Use a generic action on lost detail. Preserve plain diagnostics for failures and avoid observer-specific output when disabled.

## Risks / Trade-offs

- Inaccessible historical rows → allow residual fragments only outside safe ownership, preserve the user's output and document verified limits.
- Race between a grant and row transition → test intermediate snapshots under controlled suspension, re-entry and cancellation.
- Slow or malformed build output → test independent stream draining, generic fallback and observer failure under cancellation.
- Emulator differences → combine deterministic tests, isolated emulator integration and documented direct-terminal checks (Q9). A pseudo-terminal alone cannot validate reflow.

## Migration Plan

No configuration or data migration. Land tests with the affected paths, document the display in README and verify the normal gate. Roll back presentation and observation changes together if they affect subprocess or scheduling behavior. Preserve existing persisted run records.

## Bounded resize observations (task 1.1)

Tested with a private tmux 3.8 server, no configuration, a raw echo-disabled
PTY running cat and exact bytes sent with send-keys -H. Captured both
capture-pane -p -S - and -pJ -S - after each resize. Coordinates below are
zero-based tmux x,y and h is history_size.

- At 16×8, print SENTINEL then four CRLF-separated rows HEADER,
  a界bcde12345, B and 1234567890123456. Ending with CR gave 0,4 h0,
  then 0,3 h2 at 8×8, above the last segment. Leaving pending wrap at
  16,4 h0 followed the last segment to 8,4 h2. The joined capture
  preserved the digits as one logical line.
- Repaint six short lines starting five rows up (clamped at the top),
  then widen to 16. Erase-to-end after text joined HEAD with aaa and
  ccc with ddd (h0). Erasing each whole line before text kept all six
  separate in physical and joined captures (h2). SENTINEL and the
  inaccessible HEADER remained in history. After clearing two surplus
  rows, moving back up two and painting the final 16 digits last,
  the anchor tracked 16,2 h0 to 8,2 h1 at height ten.
- At 16×8 print SENTINEL, HEADER, A, B, C. At height two (1,1 h3)
  repaint only B and C as HEAD2 and D. Growth to eight (1,4 h0)
  restored SENTINEL, HEADER, A, HEAD2, D. Retaining the two hidden
  rows and moving up three before repaint gave exactly SENTINEL,
  HEAD3, E, F, G in both captures (1,4 h0).
- Width ambiguity is observable even with a cursor report. At 16×10
  use S as sentinel and the first four-row example. Narrow to 8×10.
  Direct xterm reported CSI 5;16 R then CSI 5;8 R (one-based DSR).
  tmux ended at 8,4 h2 with S and HEADER in history. Moving up five
  would overwrite S in xterm. Moving up three preserved S in tmux
  but left HEADER and the first part of the wide line above the
  repaint after widening. Dimensions alone cannot distinguish these
  cases. Count hard lines conservatively and never claim extra rows
  solely on predicted reflow.

A follow-up with five S lines before the same panel at 16×12, narrowed
to 8×12, repainted from three rows up and grown through 16×12 to 16×16
gave 1,8 h2. Both captures contained five S lines, HEADER, a界bcde,
HEAD2, E, F, G. Only the first two S lines were in history. The old
header was fully visible above the new band. This distinguishes the
trade-off from merely leaving inaccessible fragments in scrollback.

### Docker observation results

Docker 29.9.0 advertised both `--progress` and `rawjson` in `docker build --help`.
Two isolated `FROM scratch` builds used `--network=none --output=type=cacheonly --progress=rawjson`.
Copying a local sample succeeded with exit 0 and 5,777 bytes on stderr.
Copying a missing file failed with exit 1 and 5,743 bytes on stderr.
Both had empty stdout. Newline-delimited objects contained `vertexes` with
digest, name, started, completed and optional error fields. The failure
also included plain Dockerfile context and a final build error.

Check help only with indicators enabled. On missing support or failed help,
run the ordinary build once. On supported clients observe stderr during the
single measured build. Drop incomplete state on overflow or malformed
records and select a fixed description by digest among active operations.
Keep Docker errors and the original exit status even when observation fails.
Never start a second build to recover progress.

### Integrated terminal results

The probe delayed draws by 120 ms. Direct xterm started at 114×24, folded
at height four with `Hidden: 1 running 1 waiting 1 failed`, then ran three
bursts through 80×12, 56×8, 114×24, 66×5 and 114×24 at 70 ms intervals.
After settling, the owned rows showed one header, both running jobs,
the waiting consumer and the complete diagnostic reproduced in README.
The sentinel survived. Earlier headers and fragments remained above the
owned rows after ambiguous wrapping. Pause exposed the prompt, resume
restored the live panel and teardown left the full diagnostic.

The isolated tmux run checked physical and joined lines including history
through split, zoom and layout changes. It preserved the sentinel and
prompt, restored one live header and cleared the resumed panel before
the final diagnostic. Redirected stderr and disabled indicators emitted
no panel. CONTRIBUTING describes how to repeat these checks.

Elapsed time starts at the first monotonic sample of each distinct
action or wait in the panel snapshot, including folded rows. This gives
refresh-interval precision without coupling scheduler transitions to
terminal I/O.

### Compatibility with shutdown and hangup

Checked the delta against the living cli-activity requirements after
f405cb5 and b232159. The apply panel uses the same detachable output
and draw lock as other panels. Stop notices clear only the owned band.
A suspended package has already started, so it stops with the active
work. A consumer that never started keeps the “not started” outcome.
Neither a queued grant nor an image event overrides shutdown status.
The process runner retains grouped execution for holds. Cancellation
markers include the run directory to distinguish matching command names
and span numbers across runs.
