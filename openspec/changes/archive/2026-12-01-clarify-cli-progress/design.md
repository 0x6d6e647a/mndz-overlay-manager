# Design

## Context

CLI.Progress owns the transient stderr band, prompt pause/resume and deferred-log lifetime. Its draw loops currently read and write the entire worker state to advance a spinner. Smoke.Run executes package groups concurrently, reports a plan index before each item and produces an individual outcome after execution. Main currently feeds both that index and per-stage updates into a single advancing step handle.

## Goals / Non-Goals

**Goals** are to make progress observable at the same granularity as the work, preserve a consistent snapshot during redraw, and keep diagnostics accessible on small terminals.

**Non-goals** include a new TUI framework, a persistent dashboard, scheduler changes and new CLI flags.

## Decisions

1. Separate action-start/status from completion at each producer. Count a step only after its work completes. Keep the running description during long subprocesses and retain existing dynamic-total revisions. Audit progress-derived metrics around the callback split so span names, boundaries and outcomes continue to represent the work. Keep animation ticks local to the draw loop and read worker state once per frame.
2. Reuse the multi-row host for standalone smoke. Key smoke state by planned item identity (the plan index suffices within a run), carrying atom and optional lane as display data. Bind stage updates to the executing item. Finish the item once at its outcome, including planned skips and failures. Concurrent completion order cannot be inferred from a plan index. Keep the existing smoke result emission path.
3. Derive aggregate counts and visible rows from one snapshot. Show the second outcome line only once a skip or failure occurs. Sort by state then package, using item identity to break ties. Stable alphabetical order within a group balances tracking a package with finding active work.
4. Lay out semantic fields before applying color. Measure terminal display cells, including wide and combining characters. Shorten bars before splitting descriptions into indented lines. Query dimensions for stderr through the panel IO seam. Track the previous footprint and reflow on resize so clearing removes the whole owned band without erasing unrelated output.
5. Budget physical rows for header, outcome counts and an overflow footer before selecting whole job rows. Use the agreed state order as display priority, folding from the end. Compute per-state overflow from hidden items rather than wrapped line counts. For exceptionally small viewports, compact the summary and overflow into the available space, prioritizing the phase count.
6. Retain full item identity and diagnostic text separately from visible rows. Reuse existing deferred diagnostics or result lines where they already provide the full reason. Route missing reasons through deferred stderr, maintaining ordering and avoiding duplicate messages. Folding is purely a display decision.

## Risks / Trade-offs

- Terminal reflow varies by emulator. Exercise narrow-to-wide and wide-to-narrow transitions with a pseudo-terminal, including a prompt pause between draws.
- More explicit callback boundaries touch multiple producers. Exercise sequential checks, partial failures, revised totals, concurrent smoke and metrics-enabled runs.
- Keeping full reasons uses memory proportional to retained outcomes during the phase. Release them after deferred output is emitted.
