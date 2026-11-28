# Tasks

## 1. Config keys

- [x] 1.1 Add a count-settings record (four `Maybe Int`) to `OverlayConfig` in `src/Config/Types.hs`, parsed from `jobs`, `net-jobs`, `make-jobs` and `xz-threads` with a positive-integer check whose error names the key
- [x] 1.2 Config tests: each key accepted, zero, negative and non-integer rejected naming the key, omitted keys stay unset, existing configs unchanged

## 2. Resolution after config load

- [x] 2.1 Give `resolveCounts` the config count settings and choose `cli <|> config` per setting before the existing defaults and `C / jobs` derivation; return which layer supplied each count
- [x] 2.2 Remove count fields from `Runtime` construction in `runProgram`; fill them in the shared load path (`loadValidatedEbuildsFull`) after `applyPriorityOrDie` and have `runOutdated`, `runUpdate`, `runSmokeCommand` and `runGencache` use the returned runtime
- [x] 2.3 Parser and resolution tests: precedence per setting, option for one count leaves other keys in effect, derived tool counts follow config jobs, inapplicable key ignored, inapplicable CLI option still a usage error, bad CLI count beats bad config value

## 3. Run metrics

- [x] 3.1 Replace the `Bool` source with a three-valued source (`cli`, `config`, `default`) in `src/Metrics/Recorder.hs`; remove the four counts and `*_source` from `Invocation` and the `run_start` header; set `schemaVersion = 2`
- [x] 3.2 Add the `counts` event and emit it from the shared load path after config load, one `{value, source}` entry per applicable count; update `invocationFor` in `src/Metrics/Run.hs`
- [x] 3.3 Update `test/Test/Metrics.hs`: header has no count fields and `schema` 2; `counts` event for `outdated` (net jobs only) and `update` (all sources); event order after config load

## 4. Help and docs

- [x] 4.1 Update top-level help in `src/CLI/Parser.hs` to state that each count option also has a same-named config key; adjust help tests
- [x] 4.2 Update `README.md`: four rows in the config keys table, precedence and ignore-when-inapplicable note, pointer from the global options table; check `CONTRIBUTING.md` and `AGENTS.md` need no change per `project-docs`

## 5. Verification

- [x] 5.1 Run `openspec validate add-config-count-keys --strict`
- [x] 5.2 Run `just check` and fix failures; mark tasks complete only when it is green
- [x] 5.3 Confirm no residual `jobs_source`, `net_jobs_source`, `make_jobs_source` or `xz_threads_source` reference remains outside archived changes

## Workflow follow-up

- Archive with synced specs (`/mndz-openspec-finish`) after every task above is done.
