# Proposal

## Why

The live progress panel joins each row's state word, package, action and step bar with single spaces. Rows in the same state group therefore start their action text and step bar at different columns, so `[######----] 2/3` bars form a ragged edge and the operator has to scan for the package or action in each row. Aligning the columns makes a busy `update` or `smoke` panel readable at a glance.

## What Changes

- Within each state group (RUNNING, WAITING, FAILED, SKIPPED), the package or smoke-item column is padded to the group's widest key so the action or reason text starts at one column.
- In a group, rows that show a step bar also pad the action column to the widest such action, so the bars and fractions line up. Rows with no bar leave their trailing text unpadded.
- Column widths come from the rows in the group at the time of each frame, before rows are folded for a short viewport. They snap to the new widest row when the widest row starts or ends.
- When padding would make a row wrap that would not wrap without it, the group drops its padding and uses the unpadded layout. Padding never takes precedence over keeping bars on one line.
- All multi-row panels that share the renderer (update plan, update apply, standalone smoke) get the alignment.
- README sample panel output is updated to show the aligned columns.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `cli-activity`: gains requirements for column alignment within a state group, per-frame widths computed before folding, and alignment yielding to single-line fit. The existing row-order and viewport requirements keep their meaning.

## Impact

- Code: `src/CLI/Progress.hs` (`renderMulti`, `renderJob`, `progressLines`), with width math kept in terminal cells.
- Tests: `test/Test/Progress.hs` (new alignment, fallback and wide-character cases; the existing viewport assertions keep their meaning).
- Docs: `README.md` panel samples, per `project-docs`.
- No CLI flags, configuration, exit codes, or stdout output change. Skip and failure reasons printed after the panel clears are unchanged.

## Non-goals

- Aligning across state groups. Each group aligns on its own, so SKIPPED keys do not line up with RUNNING keys.
- Remembering a widest width across frames (no high-water mark), so no new state in the panel model.
- Changing the header lines, the `Hidden:` footer, the step-bar glyphs, spinner, colors, or row ordering.
- Changing the sequential step bars used for preflight and commits.
- Any change to package targets or PV selection.
