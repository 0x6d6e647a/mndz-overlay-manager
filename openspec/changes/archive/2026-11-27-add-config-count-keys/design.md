# Design

## Context

See `proposal.md` for motivation. Current flow, as read from the code:

```
argv --> parseOptions --> resolveCounts(cpus, cmd, opts) --> Runtime counts
                               |                                  |
                         validateCounts                  run_start header (jobs,
                         (CLI-only usage errors)         net_jobs, ... + *_source)
                                                                  |
              runCommand --> loadValidatedEbuildsFull --> loadConfigOrDie
                                                       --> applyPriorityOrDie
```

- `resolveCounts` (`src/CLI/Parser.hs`) is pure and runs in `runProgram` before any config load. The metrics gate (GNU time and directory preflight) also runs before config load, and `run_start` is written when recording starts.
- `rtJobs`, `rtNetJobs`, `rtMakeJobs` and `rtXzThreads` in `app/Main.hs` are plain `Runtime` fields read by `runOutdated`, `runUpdate`, `runSmokeCommand` and `runGencache`. All four handlers load config through `loadValidatedEbuildsFull`, which already applies priority right after load. `runEclean` and `runGitHubToken` load config separately and use no counts. `runList` loads through the same function and uses no counts.
- Process priority is the precedent: same-named config keys, option overrides key, a `priority` event recorded after load.

## Goals / Non-Goals

**Goals:**
- Config keys with CLI-over-config-over-default precedence, chosen per setting.
- Keep the metrics preflight before config load.
- One resolution path, so no handler can use unresolved counts.

**Non-Goals:**
- No second parse of the config before `Runtime` exists.
- No change to the pure derivation rules (defaults, tool-count division).
- No new global option, environment variable or per-command key.

## Decisions

### D1. Resolve counts after config load, in the shared load path

`optJobs`, `optNetJobs`, `optMakeJobs` and `optXzThreads` stay `Maybe Int` as parsed. `OverlayConfig` gains a small record of four `Maybe Int` values, validated positive at parse like `smoke-compile-cache-max-size`. `resolveCounts` gains that record and picks per setting `cli <|> config`, then applies the existing default and `C / jobs` derivation unchanged. `loadValidatedEbuildsFull` calls it after `applyPriorityOrDie` and returns the `Runtime` with counts filled in; handlers use that returned value. `Runtime` count fields move out of the construction in `runProgram` into this step.

Alternative considered: read the four keys early in `runProgram`. Rejected: it parses config twice and moves config errors ahead of the metrics preflight and phase spans, which the metrics requirements put before config load.

Alternative considered: make the counts lazily computed fields of `Runtime`. Rejected: hides the ordering and makes the metrics event timing implicit.

### D2. Inapplicable config keys are ignored, CLI inapplicable options still fail

`validateCounts` stays CLI-only and runs at parse time, so it needs no config. `resolveCounts` already yields `Counts` for every command; the unused fields for a command (for example xz threads on `outdated`) are computed but never read, as today. The `counts` event lists only applicable settings.

### D3. Validation at config parse

The four keys parse with a positive-integer check that names the key, through the same path as other keys, so any command that loads config fails on a bad value (including `list`, `eclean` and `github-token`). A bad CLI count still fails first, at parse time, so it wins over a bad config value.

### D4. Metrics: counts leave the header, a `counts` event follows config load

The header cannot carry config-sourced values because it is written before config load. `invocationFor` stops building the four settings; `Invocation` loses its four count fields; `schemaVersion` becomes 2. A new `counts` event is emitted by the shared load step right after the config loads (next to the `priority` event), with one `{value, source}` entry per applicable count and `source` one of `cli`, `config`, `default`. Source is a three-valued type replacing the `Bool` flag in the recorder.

Alternative considered: keep the header and add the event. Rejected: the header would disagree with the event whenever config supplied a value.

Alternative considered: keep schema 1. Rejected: removing header fields is not additive, and a bump lets consumers detect it.

### D5. Smoke jobs count and gencache

`gencache` and `smoke` use the same helper, so config `jobs` applies to them with their own defaults (C and 1). Config `make-jobs` applies to `update` and `smoke`; config `net-jobs` to `outdated` and `update`; `xz-threads` to `update` only, matching the CLI rules.

## Risks / Trade-offs

- [A handler uses a count before the shared load step runs] → counts are no longer set at `Runtime` construction, so a use before the step is a compile error if the fields move to the value returned by the load step; add a test that each work command's resolved counts come from the merged config.
- [Header consumers break] → `schema` becomes 2 and the proposal marks it **BREAKING**; nothing in the repo reads the removed fields except the metrics tests.
- [A key that applies to no command the operator runs looks ignored] → documented in README and help; ignoring is required so one config file serves all commands.
- [A bad key fails `list`] → accepted, same as other malformed config values.

## Migration Plan

No data migration. Existing configs without the keys behave as before. Operators reading run headers switch to the `counts` event. Rollback is reverting the change; run files written with schema 2 are not read by the program.
