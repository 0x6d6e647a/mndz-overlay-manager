# Proposal

## Why

Run metrics are the only record of a past or unattended run, and they do not say why a run failed. On 2026-12-22 an `update` refused because the overlay branch was ahead of its upstream. Its `run.jsonl` showed only that `phase.mutate` failed; the reason went to stderr alone. Of the 87 recorded runs that exited non-zero without an interrupt, 59 have no reason text on any package span.

The outcome label is also wrong, in both directions. That refusal is labelled `completed` although no package was touched, because the early-exit window closes when `update` starts planning. All 33 failed `smoke` runs are labelled `early-exit`, although 26 of them had run items, because `smoke` never closes the window at all.

## What Changes

- `run_end` gains `reason` on every run that exits non-zero without being interrupted: the refusal text, the number and names of the packages or smoke items that failed, or the text of an uncaught exception.
- `run.jsonl` gains a `log` event, with `level` and `message`, for each error and warning the manager logs, whatever the verbosity.
- **BREAKING (metrics format):** `outcome` takes five values, and `completed` now means exit status 0 only.

  | Outcome | Meaning |
  |---------|---------|
  | `completed` | exit status 0 |
  | `early-exit` | non-zero exit before the command's own work began |
  | `failed` | non-zero exit after it began |
  | `crashed` | an uncaught exception |
  | `interrupted` | unchanged |

- Early exit ends where each command's own work begins, instead of at the first package progress row. For `update` that is after planning, the disk gate, the sync check, the smoke gate prerequisites and the signing unlock.
- `schema` becomes 3, so older and newer outcome labels can be told apart.
- Recorded reasons and messages are redacted like command arguments, stripped of terminal colour codes, and cut at 4,096 characters.
- A failed smoke run's span ends `fail` with its stage and reason. A package that fails or is skipped before it starts gets a span carrying its reason.
- `packages.failed` counts packages only. A failure of the whole run, such as a failed signing unlock, no longer counts as one failed package.
- The README's run-metrics section describes the outcomes, `reason` and the `log` event.

## Non-goals

- Changing any exit status, any message on stderr, or `hangup.log`.
- Recording informational or debug log lines, or the output of child processes.
- A `run_end` for a process killed by a signal it does not handle.
- A reader or report command for `run.jsonl`, or rewriting older runs.
- Interrupt handling, the `shutdown` field and abandoned runs, which stay as they are.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `run-metrics`: the `log` event and schema 3; the outcome values and where early exit ends; `reason` on `run_end`; redaction and length of recorded messages; spans for failed smoke runs and unstarted packages; what `packages.failed` counts.
- `project-docs`: the README documents the outcomes, `reason` and the `log` event.

## Impact

- `src/Metrics/`: a new `Metrics.Failure` module; `Recorder.hs` (classification, footer, schema); `Core.hs` (work-started marker).
- `app/Main.hs`: `dieError` and the four exits that bypass it, the logger wiring, the package counters, and `smokeRunIn`.
- `src/CLI/Progress.hs`: spans for unstarted packages, and the logger that emits held lines.
- `src/Update/Apply.hs`, `src/Update/Distfiles.hs`, `src/Smoke/Run.hs`, `src/Smoke/Container.hs`: work-started calls, failure names, and the shared colour-code stripper.
- Tests: `test/Test/Metrics.hs`, `Waves.hs`, `SmokeRun.hs` and `CLI.hs`.
- `README.md`. No program in the repository reads `run.jsonl`, and there are no new dependencies.
