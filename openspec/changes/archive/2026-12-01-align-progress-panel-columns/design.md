# Design

## Context

All multi-row panels (update plan, update apply, standalone smoke) render through one pure function, `renderMulti` in `src/CLI/Progress.hs`. It sorts jobs by state then display key, calls `renderJob` per row, then `fitRows` folds rows to the terminal height. `renderJob` builds each row as one string, `"<marker> <key> <reason>"`, and `progressLines` appends `" " <> bar <> " " <> fraction` after it, shrinking the bar before wrapping. `description` and `wrap` both pass text through `cleanText` (`unwords . words`), which collapses repeated spaces. Width is measured in terminal cells (`cells`, `cellWidth`).

See proposal.md for motivation and scope.

## Goals / Non-Goals

**Goals:**
- Align the key column and, for rows with a bar, the action column within each state group.
- Keep `renderMulti` pure and stateless.
- Never wrap or shorten bars more than the unaligned layout does.

**Non-Goals:**
- Cross-group alignment, remembered widths, or changes to the header, footer, colors, ordering or sequential step bars.

## Decisions

**1. Compute widths per group per frame, from `ordered` in `renderMulti` (before `fitRows`).**
`ordered` is already grouped by `jobState`. Widths are the maximum `cells` over the group's rows, so columns snap to the current widest row. Alternatives: a high-water mark (needs width fields in `MultiState`, reset rules for resize and teardown) and a fixed minimum width (arbitrary, wastes narrow terminals). Computing before folding keeps columns stable when the viewport folds rows.

**2. Pad after cleaning, not through `cleanText`.**
`renderJob` currently cleans the whole row, which would erase padding. Instead, clean key and action separately, then pad each with spaces to the group width using `cells` (so double-width and combining characters align). The padded row is then used directly when it fits, bypassing `wrap`'s cleaning. The unaligned fallback keeps today's code path.

**3. Column layout.**
Label is `marker <space> paddedKey <space> paddedAction` for rows with `ajStepTotal > 1`, then `<space> bar <space> fraction`. For other rows it is `marker <space> paddedKey <space> reason` with no trailing padding. The action width considers only bar-bearing rows. Because every bar row in a group has the same label width, `progressLines` computes the same remaining width and bars come out the same size.

**4. Fallback is per group and all-or-nothing.**
A group aligns only if, for every row that fits on one line unaligned (using `progressLines`' existing `remaining >= 2` test for bar rows, or total cells `<= width` for others), the padded form also fits. If any row would newly wrap, the whole group uses the existing unaligned rendering. This keeps the guarantee that bars shrink before text wraps and avoids mixed alignment inside a group.

**5. `JobState` rows grouped by `jobState` already; no change to ordering or `fitRows` signature.**
`renderJob` gains a layout argument (key width, action width or "unaligned") derived from the group. `fitRows` keeps receiving `(Color, [String])` per job.

## Risks / Trade-offs

- [Columns shift when the widest running row starts or ends] → Accepted; the running group changes slowly and skipped, failed and waiting groups mostly only grow.
- [Padding spaces collapse if a later change routes aligned rows back through `wrap` or `cleanText`] → Test asserts exact column positions with colour off.
- [Existing viewport assertions use infix matches such as `RUNNING dev-util/a-first checking`] → That row has no bar, so its action is not padded and the assertions keep holding; add cases for padded groups.
- [Wide characters misalign if width uses `length`] → Pad with `cells`; test with `界` and a combining mark.
