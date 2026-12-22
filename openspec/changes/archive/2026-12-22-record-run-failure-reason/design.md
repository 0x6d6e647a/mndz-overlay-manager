# Design

## Context

See proposal.md (Why) for the motivation. The current state that shapes the approach:

- **Exits.** `dieError` (`app/Main.hs:1473`) logs an error and throws `ExitFailure 1`. It has about 40 call sites and no access to the recorder. Four more exits bypass it: target errors (`:381`), an empty selection (`:385`), failed packages (`:725`) and failed smoke runs (`:942`).
- **Classification.** `withRunMetrics` (`src/Metrics/Run.hs`) already receives the command's result as `Either SomeException ()` and passes it to the pure `classifyRunEnd` (`src/Metrics/Recorder.hs:376`). The recorder decides "work started" from the first `package` span (`packageSpanName`), which `update` opens while planning and `smoke` never opens.
- **Refusals in `update`.** A refusal is either a `Left` from `runUpdatePhases` or an `ApplyHardFail` with an empty package name. `app/Main.hs:719` turns a lone one of the latter into `dieError`, but `:715` still counts it as a failed package.
- **Logging.** While the activity panel is open, `holdingLogger` queues messages (`src/Logging/Bootstrap.hs`). When it closes, `flushLogHold` sends them through `pcLogger` again (`src/CLI/Progress.hs:513`, `:1120`).
- **Tests.** No test runs the executable, so anything that lives only in `app/Main.hs` is untested. `test/Test/Waves.hs` drives the real `runUpdatePhases` with fakes.

## Goals / Non-Goals

**Goals:**
- A failing exit cannot reach the footer without a reason.
- One place each for classification, for cleaning recorded text, and for recording log lines.
- The incident is reproducible in a test, from the sync refusal to the `run_end` line.

**Non-Goals:**
- Threading the recorder through every `dieError` caller.
- A general structured-logging layer.
- An executable-level test harness.

## Decisions

### D1. A failing exit is an exception that carries its reason

A new `Metrics.Failure` module defines `newtype RunFailure = RunFailure Text`, an exception. `dieError` logs its message as before, then throws `RunFailure msg` instead of `ExitFailure 1`. The four other exits throw it too, with the text from D4. `runProgram` catches `RunFailure` outside `withRunMetrics` and exits with status 1. The catch covers `--no-metrics` and unrecorded commands as well, so exit statuses do not change.

The reason then arrives in the result `classifyRunEnd` already takes, so it stays pure. An interrupt during the unwind replaces the exception, and the reason with it, which gives interrupted runs no `reason` without a special case.

A plain `ExitFailure n` can still arrive from code that does not use `RunFailure`. It is classified the same way, with the reason `exited with status <n>`, so the spec's guarantee holds.

*Alternative considered:* an `mSetReason` operation called before exiting. Rejected: `dieError` would need the recorder at every call site, a missed call would be silent, and a reason set before an interrupt would have to be cleared.

### D2. Classification

`classifyRunEnd workStarted result` returns exit status, outcome and an optional reason:

| Result | Status | Outcome | Reason |
|--------|--------|---------|--------|
| success, `ExitSuccess` | 0 | `completed` | none |
| `UserInterrupt` | 130 | `interrupted` | none |
| `RunFailure t` | 1 | `early-exit` or `failed` | `t` |
| `ExitFailure n` | n | `early-exit` or `failed` | `exited with status <n>` |
| `ErrorCall msg` | 1 | `crashed` | `msg` |
| any other exception | 1 | `crashed` | `show e` |

`show e` is used rather than `displayException`: on GHC 9.10.3 the latter appends a call-stack backtrace to a `SomeException`. For an `error` call even `show` includes the call stack, so its message is taken alone. Rendering the text can itself throw, so it is forced inside a synchronous-only `try`, with a fixed fallback text. An empty text gets the same fallback, because a `reason` is never empty. Otherwise recording could replace the original exception.

`run_end` writes `reason` directly after `outcome`. `abandonRunEnd` passes none.

### D3. An explicit work-started marker

`Metrics` gains `mWorkStarted :: IO ()`, a no-op when recording is off. The recorder drops `packageSpanName` and its test in `spanStartWith`. The calls:

| Command | Where |
|---------|-------|
| `update` | `applyOverlayFromPlan` (`src/Update/Apply.hs`), once the git work tree check and the atom closure session have succeeded |
| `smoke` | `runSmoke` (`src/Smoke/Run.hs`), inside the session, before the first item |
| `gencache` | `runGencache` (`app/Main.hs`), directly before `gencachePackages` |
| `eclean` | `cleanManagerDistfilesKeeping` (`src/Update/Distfiles.hs`), after both refusals, before the first removal |
| `outdated` | `runOutdated` (`app/Main.hs`), on entering `check` |

In `update`, planning, disk gate, SSH, sync, gate prerequisite and signing refusals all happen earlier. A failed image build is charged to its units inside `applyOverlayFromPlan`, so it counts as `failed`. So does a run in which every package failed planning.

*Alternative considered:* deriving it from the phase. Rejected: the sync and signing refusals happen inside `phase.mutate`.

### D4. Reasons for failed packages and smoke runs

- `Update.Apply` gains a pure function beside `foldExitHardFail` that builds the reason from the outcomes. Run-level messages (empty package name) come first, then `2 packages failed: dev-util/codex, dev-util/mise`, with each package once in outcome order.
- A second pure function returns the applied, skipped and failed counts, leaving run-level failures out of the failed count. `runUpdate` uses both.
- `SmokeSummary` keeps the names of failed items (`typedAtom`) instead of only their number, and `runSmokeCommand` builds `1 smoke run failed: <atom> [prefix]` from them.
- `resolveCommandSelection` joins several target errors with line breaks. Each is still logged on its own line.

### D5. Log events come from one hook on the logger

`Metrics.Failure` provides a log action that writes a `log` event for messages of severity warning and above, through `mEvent`. It swallows synchronous failures. `runProgram` composes it with the existing logger once the recorder exists and uses the result for `usingLoggerT`, `rtLogger` and `pcLogger`. The hook sits outside the verbosity filter and the hold, so it sees every message when it is logged.

Held messages must not pass the hook again when the panel flushes them. `ProgressConfig` gains `pcHeldLogger`, which `mkProgressConfig` sets to the plain logger and nothing overrides; both `flushLogHold` calls use it.

The writer's own "metrics recording stopped" warning goes through `rsWarn`, which keeps the plain logger.

*Alternative considered:* hooking inside `holdingLogger`'s sink. Rejected: held messages would be recorded late, and the verbosity filter would hide some.

### D6. One cleaner for recorded text

`cleanRecordedText :: (Text -> Text) -> Text -> Text` in `Metrics.Failure` strips colour codes, redacts, then cuts at 4,096 characters and appends `... [<n> more characters]`. Stripping comes first, so a colour code inside a token cannot hide it from redaction. The cut comes last, so a secret is never left half recorded.

`stripAnsi` moves from `src/Smoke/Container.hs` to this module, and `Smoke.Container` imports it.

The recorder applies the cleaner to `run_end.reason`, to `log` messages, and to any `reason` attribute on a span's end. Package span reasons are recorded raw today, and the same text would otherwise appear redacted in one place and raw in another. Doing it in the recorder means no caller can forget it.

### D7. Span fixes

- `instrumentMultiHandle` (`src/CLI/Progress.hs`) remembers which packages have had a span. When `mhFail` or `mhSkip` arrives for one that has not, it opens and closes a `package` span with the reason. A second failure of an already finished package adds nothing.
- `smokeRunIn` (`app/Main.hs`) uses `withSpanResult` instead of `withSpan`. The mapping from `RunOutcome` to outcome and attributes (`stage`, `reason`) is a pure function in `Smoke.Container`, next to `RunOutcome`, so it can be tested.

### D8. Schema 3

`schemaVersion` becomes 3. `reason` and `log` are additive and would not need it, but `completed` changes meaning, and a reader cannot otherwise tell which meaning a run uses.

## Risks / Trade-offs

- [A handler between `dieError` and `runProgram` that treats `ExitCode` specially would miss `RunFailure`] → `app/Main.hs` has no such handler. The new catch is the only place that maps it, and a test covers the exit status through `withRunMetrics`.
- [A `log` event repeats text that `run_end` or a span also has] → Accepted. It is a few lines per run, against thousands of span lines.
- [Messages may contain secrets the recorder does not know] → The same limit already applies to recorded arguments. Every token is registered before it is used.
- [Outcome counts across older and newer runs are not comparable] → `schema` tells them apart, and the README says so.
- [`crashed` also covers environment faults, such as an unhandled full disk] → The `reason` says which it was.

## Migration Plan

Nothing to migrate: older run files stay as they are, and no program in the repository reads them. Reverting the change restores schema 2.
