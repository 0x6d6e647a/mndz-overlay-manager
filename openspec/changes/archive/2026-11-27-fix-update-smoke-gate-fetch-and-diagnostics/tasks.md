# Tasks

## 1. Route published dependency assets

- [x] 1.1 Extend `testShimUnderSh` and the setup assertions before changing routing. Render the real script, run it with `sh` and fake stock fetch and resume commands, and demonstrate the regression for another tag. Cover own-tag hit and misnamed or missing file, an empty staging directory, both Codex publish tags, overlapping tag names, another tag with the same basename, an upstream URL, and stock failure status. Verify output bytes, exit status, full requested URL on a miss, and whether stock ran.
- [x] 1.2 Extend the gate tests before changing request wiring. Verify a selected direct provider blocks the dependent's snapshot while mid-flight. After commit and after a hold, verify the snapshot yields the corresponding new or old dependency asset URL and that it reaches stock fetch. Cover reuse and GitMv units with no shim.
- [x] 1.3 Thread the unit's intended publish tags from materialization to the generated shim. Verify the new shell and gate regressions pass, including a newly harvested V8 asset and exact tag matching with a slash boundary.

## 2. Report actionable failure details

- [x] 2.1 Add process failure fixtures before changing selection. Use the November 26 Codex ACP fetch excerpt and trailing loopback notices, a stock-fetch failure with an earlier mirror 404, a normal compile failure, and the Codex V8 GLib excerpt. Assert the failure reason and log path through the smoke runner. Cover existing disk-full and configure-cache diagnostics.
- [x] 2.2 Add check and held-entry fixtures before shortening the summaries. Use the Autolith version traceback and registry undefined-function failure. Assert the expected check name and cause, preservation of timeout or expectation details, a concise held detail with the failing stage log, and full command output in that log. Assert the Codex ACP fetch fixture preserves its full URL in held detail.
- [x] 2.3 Implement diagnostic selection for logged process stages and check failures. Verify the new fixtures pass and existing stage-only stdout, metrics, and per-run held outcomes still pass their tests.

## 3. Verify the combined behavior

- [x] 3.1 Run `openspec validate fix-update-smoke-gate-fetch-and-diagnostics --strict` and the full `just check` pipeline.
- [x] 3.2 Run `update codex-acp` with committed Codex frozen at 0.163.0 and verify the dependency gate gets past the published crates and V8 fetches. On the known missing-GLib reproduction, verify `held.json.detail` reports `fail: dependencies`, names `glib-2.0`, and links `dependencies.log`. If the environment already supplies GLib, record the observed result and verify the GLib diagnostic using the regression fixture.
- [x] 3.3 Verify a controlled fetch failure records the full failing URL and the relevant stage log path in `held.json.detail`. Check the captured Codex ACP fixture selects the asset URL over the earlier mirror 404 and the trailing loopback notices.

## Workflow follow-up

- Sync the approved deltas into the main specs during closeout. Verify every modified requirement retains its applicable scenarios and the living specs describe the resulting behavior. Validate the merged specs before closing the change.
