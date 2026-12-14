# Tasks

## 1. Inline rendering and recovery

- [x] 1.1 Run the bounded resize experiment in the design before selecting recovery logic. Record cursor, history and sentinel evidence for tail versus full erasure, anchor positions, right-margin wrapping and the four-to-two-to-eight row sequence. Verify recoverable stale rows disappear without erasing earlier output.
- [x] 1.2 Update both CLI.Progress hosts to track safe ownership, invalidate on resize bursts and restore cursor position through draw, pause, clear and failure. Extend Test.Progress with changing dimensions, same-size bursts, wide and combining characters, single-row and unknown-size terminals. Assert one synchronized write and cursor restoration.
- [x] 1.3 Add isolated terminal integration coverage for split, zoom, layout cycling, slow draws, prompt pause and teardown. Inspect physical and joined lines, including scrollback, for duplicates, merged rows and sentinel loss. Document reproduction, observed limits and test prerequisites in CONTRIBUTING and operator behavior in README. Keep terminal-specific tools out of production.

## 2. Grant-aware update display

- [x] 2.1 Connect CLI.Jobs transitions to consistent progress snapshots. Use deterministic grant barriers in scheduler tests to verify release, queue, resume, cancellation, exclusive compression and push inheritance at one and two slots without changing grant order.
- [x] 2.2 Wire apply, gate, disk, dependency, pack and repository-lock waits to typed reasons. In Test.Waves or Test.Apply reproduce two executing smoke jobs, ten pack waiters and three execution waiters. Verify the disk-to-slot transition and unchanged admission and metrics outcomes.
- [x] 2.3 Render jobs and pack usage alongside phase or outcome counts. Test `2/2 jobs | 0/1 pack`, a granted pack, hidden running work, short displays and detailed failure retention. Check the README example against a captured frame.

## 3. Operation lifetime and elapsed time

- [x] 3.1 Preserve version, step and total across suspension, hiding bars until execution resumes. Test 2/9 pack resumption, provider and gate waits, version changes and dynamic reuse totals.
- [x] 3.2 Reset counters for distinct work in materialize and publication paths. Reproduce a completed 9/9 sequence followed by a package-wide prune wait and version-specific checks. Verify repeated gates do not inherit stale bars or duplicate completions.
- [x] 3.3 Add monotonic action and wait timing. Test immediately below and at 30 seconds, multi-hour waits, reason changes, repeated status reports, narrowing and restoration with a controlled clock. Document timer and waiting-row behavior in README.

## 4. Materialize image activity

- [x] 4.1 Scope the image row to actual execution in Spine and Apply. Exercise sequential, concurrent, re-entry, bootstrap and ensure-only paths with test doubles. Verify one grant, stable package counts, visibility with all consumers waiting and cleanup on success, failure and interruption.
- [x] 4.2 Report completed preparation steps in Materialize.Ensure. Test full build at 4/6, warm reuse, override inspection, empty requirements and failed steps. Check bootstrap handoff restores the package row.
- [x] 4.3 Extend provider tests for clean HEAD fallback, dirty failure, multiple providers, delayed bun-bin commit and independent work. Verify released consumers show their next wait or action while withheld consumers still name the provider.
- [x] 4.4 Document the image row, counters and shorter preparation paths in README and compare examples with synthetic frames.

## 5. Live Docker detail

- [x] 5.1 Establish structured event and error formats from fixtures or an isolated minimal build. Record the capability check and fallback, including how unsupported output avoids a second build.
- [x] 5.2 Extend measured process execution with optional live observation. Test concurrent stream draining, slow or failed observers, preserved failure diagnostics, byte accounting, redaction and child cleanup on cancellation with metrics on and off.
- [x] 5.3 Integrate bounded build status updates. Test partial, malformed, oversized, cached, concurrent, sensitive and missing events. Verify safe action text, stable timer and fraction, no duplicate invocation and no raw progress leakage with disabled indicators. Document fallback in README.

## 6. Integrated verification

- [x] 6.1 Exercise the complete presentation in a direct terminal and an isolated multiplexer session with repeated rapid width and height changes, delayed rendering and prompts. Record observed results including single-header recovery, scrollback safety, folded counts and complete final diagnostics. Verify redirected stderr and `--no-progress` remain free of chrome.
- [x] 6.2 Review the cli-activity delta against the living spec for merge completeness and stale wording. Check compatibility with cli-concurrency, ensure-materialize-image and run-metrics. Run `openspec validate improve-cli-progress-reliability --strict` and `just check` (hk check) and resolve failures before marking work complete.

## Workflow follow-up

- Merge the reviewed delta into cli-activity, scrub stale wording and validate the merged capability during finalization.
- Archive after review. Keep the compression fairness investigation separate.
