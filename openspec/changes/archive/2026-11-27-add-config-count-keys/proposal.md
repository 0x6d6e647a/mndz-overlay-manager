# Proposal

## Why

`--jobs`, `--net-jobs`, `--make-jobs` and `--xz-threads` size every `update`, `smoke`, `outdated` and `gencache` run, yet they can only be given on the command line. An operator who always runs with the same counts must retype them or wrap the binary. Process priority (`nice`, `ionice-class`, `ionice-level`) already has same-named config keys that the command line overrides; the parallelism counts should work the same way.

## What Changes

- Add four optional top-level config keys: `jobs`, `net-jobs`, `make-jobs` and `xz-threads`. Each is a positive integer and means the same as the matching option.
- Precedence per setting: command-line option, then config key, then the existing derived default. Derived tool-count defaults (`make-jobs`, `xz-threads`) use the merged jobs value, so config `jobs = 1` makes the omitted tool counts default to the host processor count.
- A config key for a setting that does not apply to the running command is ignored. Only an explicit command-line option for an inapplicable setting remains a usage error.
- An invalid config value (zero, negative, non-integer) is a config error naming the key, reported by any command that loads config, as for `nice`.
- Counts are resolved after the config loads. A bad command-line count still fails as a usage error before config load, so it wins over a bad config value.
- **BREAKING**: run metrics move the resolved counts out of the `run_start` header, which is written before config load, into a new `counts` event emitted right after config load. Each entry records `value` and `source` (`cli`, `config` or `default`); settings that do not apply to the command are absent. The header no longer carries `jobs`, `net_jobs`, `make_jobs`, `xz_threads` or their `*_source` fields, and `schema` becomes 2.
- Help text and `README.md` document the four keys beside the options.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `cli-concurrency`: the four counts gain config keys, per-setting precedence, ignore-when-inapplicable behavior, and config validation; defaults derive from the merged jobs value.
- `run-metrics`: the header drops the four counts and their sources; a new `counts` event records resolved values with `cli`, `config` or `default` source; `schema` is 2.
- `cli-help`: help documents that each count also has a config key.
- `project-docs`: `README.md` documents the four new config keys and the precedence.

## Non-goals

- No change to default values, applicability rules for command-line options, or the nested work-budget formula.
- No config keys for other global options, and no per-command or per-package count overrides.
- No environment-variable layer for counts.
- No change to how process priority is merged or recorded.
- No change to `portage-build-parallelism`: the make-job count it consumes is the same resolved value, whatever its source.
- No package target or PV selection change; PV is still never a CLI argument.

## Impact

- Code: `src/Config/Types.hs` and `src/Config/Loader.hs` (four keys, positive-integer validation), `src/CLI/Parser.hs` (`resolveCounts` takes config values; `validateCounts` unchanged for CLI), `app/Main.hs` (counts resolved after config load in each work handler through one shared helper; `Runtime` count fields), `src/Metrics/Recorder.hs` and `src/Metrics/Run.hs` (header fields removed, `counts` event added, `schemaVersion = 2`), and tests that build an `Invocation`, parse config, or read the header.
- Specs: the four capabilities above.
- Docs: `README.md` config keys table and global options table; no CONTRIBUTING or AGENTS change expected.
- Operators: tools that read `invocation.jobs`, `net_jobs`, `make_jobs`, `xz_threads` or their sources from a run header must read the `counts` event and check `schema`.
