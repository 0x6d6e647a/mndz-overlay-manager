# Proposal

## Why

`outdated` and the plan phase of `update` are network-bound, yet both are throttled by `--jobs`. For `update`, `--jobs` defaults to `min(2, CPUs)` because it also sizes build and gate slots, so planning runs two packages at a time even though `outdated` runs one per CPU. Recorded `update` runs show the plan phase at 97–100% slot use for 54–79s with `--jobs 2`, against 18–35s at `--jobs 8` for the same work. Plan is a barrier: classify and mutate cannot start until it finishes. Network concurrency should be its own knob, independent of how many packages are applied or gated at once.

## What Changes

- Add global `--net-jobs N`, a positive integer. It bounds concurrent per-package network work: the check loop of `outdated` and the plan phase of `update`.
- `--net-jobs` defaults to the host processor count (the value `nproc` reports) for both commands. It does not depend on `--jobs`. An explicit value wins, including above the processor count.
- The nested Go/deps planning work budget becomes `2 * net-jobs` (non-positive treated as 1 before doubling), instead of `2 * jobs`.
- **BREAKING**: `--jobs` no longer applies to `outdated`. `--jobs N outdated` is a usage error before workload setup. `--jobs` still applies to `update`, `smoke` and `gencache`.
- `--net-jobs` is a usage error for every command other than `outdated` and `update`.
- `update` keeps `--jobs` for apply slots, gate and pack scheduling, disk admission and image build. `--make-jobs` and `--xz-threads` defaults stay `max(1, floor(CPUs / jobs))`.
- Run metrics: `run_start` records the resolved `net_jobs` and its source for `outdated` and `update`, and no longer records `jobs` for `outdated`. Check and plan slot waits use `slot.wait` kind `net`; execution slots keep kind `jobs`.
- Help text and `README.md` describe `--net-jobs` and drop `--jobs` from `outdated`.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `cli-concurrency`: parallelism flag set and applicability, command defaults, package execution slots (checks and planning move to net jobs), and the nested work budget formula and scenarios.
- `outdated-command`: concurrent checks are bounded by the net jobs limit, and the list of global options that apply drops `--jobs` in favor of `--net-jobs`.
- `update-apply`: the check and plan concurrency scenario is bounded by the net jobs limit.
- `cli-help`: top-level and per-command help document `--net-jobs` and no longer list `--jobs` for `outdated`.
- `run-metrics`: the run header records net jobs, and check and plan waits use slot kind `net`.

## Non-goals

- No change to apply, gate, pack, disk-admission or image-build concurrency; those stay on `--jobs`.
- No change to `smoke` or `gencache` concurrency, or to their `--jobs` defaults.
- No change to `--make-jobs` or `--xz-threads` defaults or applicability.
- No per-subcommand flag placement: `--net-jobs` is global, before the subcommand.
- No change to the check cache, its TTL, or GitHub rate-limit handling.
- No package target or PV selection change; PV is still never a CLI argument.
- No removal or redesign of the nested work budget; it only follows the new input.

## Impact

- Code: `src/CLI/Parser.hs` (option, `validateCounts`, `resolveJobs`, help footers), `app/Main.hs` (runtime counts, `outdated` check call, deps plan ops for `outdated` and `update`, plan call), `src/Update/Check.hs`, `src/Update/Apply/Plan.hs` and `src/Update/Spine.hs` (plan fan-out input), `src/CLI/Jobs.hs` (slot kind), `src/Metrics/Run.hs` and `src/Metrics/Recorder.hs` (invocation header), and tests that build an `Invocation` or exercise parser counts and slot kinds.
- Specs: the five capabilities above.
- Docs: `README.md` global options table and command examples; no CONTRIBUTING or AGENTS change expected.
- Operators: scripts that pass `--jobs` to `outdated` must switch to `--net-jobs` or drop it. Expected effect is a shorter cold-cache `update` plan phase (roughly 30–45s on an 8-CPU host); apply time is unchanged.
