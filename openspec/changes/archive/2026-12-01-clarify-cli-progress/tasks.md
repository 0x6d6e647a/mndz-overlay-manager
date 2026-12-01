# Tasks

## 1. Count completed work

- [x] 1.1 Separate descriptions from completion in the multi and sequential progress handles. Migrate preflight, commit/push, check and apply producers. Test a blocked one-step check at 0/1, a failed step, and a multi-step package with a revised total.
- [x] 1.2 Isolate spinner ticks from worker state in both hosts. Exercise a worker completion overlapping a draw and verify the next frame preserves it.
- [x] 1.3 Adapt instrumentation and disabled handles. Verify existing phase/step spans, outcomes and functional results with metrics enabled and progress disabled.

## 2. Show concurrent smoke items

- [x] 2.1 Carry item identity, atom and lane through start, stage and outcome callbacks into the multi-row host. Test two overlapping items finishing out of order, multiple lanes of one package, and planned skip/fail outcomes. Assert one increment per terminal item and existing result-line order semantics.
- [x] 2.2 Document standalone smoke item totals and concurrent rows in the README smoke section. Check its example against a representative frame.

## 3. Present states and outcomes

- [x] 3.1 Render the conditional outcome line and ordered state, identity, description and step fields. Test clean and mixed frames with color disabled and enabled, alphabetical order within groups, provider names, spinner presence and single-step bar omission.
- [x] 3.2 Explain finished counts and retained outcomes beside the README progress guidance. Check the documented mixed example against the renderer.

## 4. Fit the terminal and preserve reasons

- [x] 4.1 Add injectable stderr dimensions and measure styled text in display cells. Test compact bars and wrapped continuations with long keys, wide characters and a narrow sequential step.
- [x] 4.2 Budget physical rows, fold skips first, and summarize hidden items by state. Test mixed overflow, very small dimensions and restoration of retained rows after growth.
- [x] 4.3 Update redraw, pause and teardown to handle reflow of the previous band. Verify resize in both directions using a pseudo-terminal and check for stale lines or damage to preceding output.
- [x] 4.4 Trace skip/fail reason delivery across check, apply and smoke. Fill diagnostic gaps in deferred stderr and verify each full reason survives folding, with existing stdout formats and log ordering preserved. Document folded counts and where reasons appear in README.

## 5. Integration gates

- [x] 5.1 Run strict change validation and just check. Verify interactive progress, prompt ownership, non-TTY output and --no-progress through the affected entry points.

## Workflow follow-up

- At archive, merge the cli-activity delta into the living spec and check the resulting retention and viewport rules for contradictory wording.
