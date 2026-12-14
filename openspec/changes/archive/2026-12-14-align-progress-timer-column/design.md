# Design

## Context

In `src/CLI/Progress.hs`, `renderTimedMulti` computes row layout by state, tracks elapsed time using the underlying action, and appends a timer to each rendered row that fits. Height folding follows row rendering. See [proposal.md](proposal.md) for the motivation.

## Goals / Non-Goals

- Goal — Find a common timer start column without feeding timer width back into row layout.
- Non-goal — Change how the renderer identifies an operation or tracks when it began.

## Decisions

1. **Lay out base rows first.** Reuse `groupLayout` and `renderRow` at full frame width. Measure the resulting single-line prefixes in terminal cells, including the current action and any bar and fraction. Anchor each timer two cells past the longest eligible prefix. Reserving timer space during base layout would compete with actions and bars.
2. **Use the current group before height folding.** Consider rows at or past the existing 30-second threshold. Including younger rows would let them displace timers while their own timer cells are empty. Append padding only when displaying a timer. Keep the original state and row order when passing the result to `fitRows`.
3. **Check fit for the whole column.** Test the shared start plus the widest formatted duration against frame width, including hour fields longer than two digits. A per-row fit could display timers at different positions in the fallback layout. Keep updating the monotonic timers when the column is hidden so a wider frame can display their current values.

## Risks / Trade-offs

- An action change or a timer reaching 30 seconds can move its group's column. Recompute once per frame so all visible timers move together.
- A long duration can hide otherwise displayable timers in its group. The shared fit rule retains all space available to the primary row fields.
