# Tasks

## 1. Update progress timer layout

- [x] 1.1 Lay out elapsed time by state in `src/CLI/Progress.hs` and extend `test/Test/Progress.hs`. Verify equal timer start columns for RUNNING rows with and without a step bar, independent WAITING alignment, a minimum two-cell gap, and stable placement when eligible rows are folded. Check terminal-cell measurement and that sub-threshold or wrapped rows contribute no padding or width.
- [x] 1.2 Verify the group-wide fit fallback with a frame where one timer could fit by itself. Check that narrowing hides all timers in that group and preserves the base rows, then widening restores current values. Preserve existing timer threshold, reset, and long-hour coverage while updating assertions that expect a one-space gap.
- [x] 1.3 Update the existing README paragraph on update progress and verify that it describes the per-state columns and the resize behavior.

## 2. Verify the change

- [x] 2.1 Run `openspec validate align-progress-timer-column --strict` and `just check` (which runs `hk check`). Mark work complete once both pass.

## Workflow follow-up

- During archive, merge the CLI activity delta into the living spec and check that the elapsed-time and alignment requirements agree and contain no change-specific wording.
