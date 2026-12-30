# Proposal

## Why

The program has two planners for Go packages. `outdated`, `update` and `rebuild` use the shared planner of all `DepsAndAssets` ecosystems. The older one runs only in tests. Seven tests of version planning check the old one, so they would pass even if the real planner broke.

The old planner also hides a rule that no longer means anything. `cli-concurrency` requires a second limit on planning work, twice as large as `--net-jobs`. The real planner follows it only in part, and the limit never holds anything up: each package plans one step at a time, so there are always at least twice as many slots as packages that want one. In 159 of the 160 recorded runs that used it, no wait for a slot reached 5 ms.

This was waiting for `remove-upstream-file-memos`, which edited the same files and is now committed as `957d533`.

## What Changes

- Remove the old Go planner, and the value that `update` builds for it and never reads.
- Remove the second limit on planning work. `--net-jobs` remains the limit on simultaneous checks and plans. The program sends no more requests at once than before.
- **BREAKING** for readers of recorded runs: the format number of `run.jsonl` goes from 3 to 4, because the `slot.wait` spans of kind `work` are gone. All other kinds stay.
- Move three of the seven tests to the real planner and delete the ones that repeat other tests.
- Test on every version walk that stopping early gives the same plan as reading every version, for many random inputs.
- Let the shared setup of the apply tests supply the placeholders that the tests spell out 25 times today.

Plans, messages, exit statuses and requests stay the same.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `cli-concurrency`: remove the requirement of a work budget for planning, and the mention of it in "Threaded RTS for concurrent package and nested work", which gets a new name.
- `go-tree-lanes`: remove "Concurrent go.mod version probes under work budget", and the mentions of the budget in "Newest-first go.mod probing with early exit".
- `update-command`: the plan phase no longer keeps a separate work budget. `--net-jobs` still bounds it.
- `run-metrics`: the format number is 4, a removal raises it, and there are no waits of kind `work`.
- `project-docs`: `README.md` says which format numbers the outcome meanings and the `work` waits belong to.

## Impact

- **Code:** `src/Update/Go/Plan.hs`, `src/Update/Go/Lanes.hs`, `src/Update/Deps/Plan.hs`, `src/CLI/Jobs.hs`, `src/Update/Apply/Env.hs`, `src/Update/Spine.hs`, `src/Metrics/Recorder.hs` and `app/Main.hs`.
- **Tests:** `test/Test/Lanes.hs`, `test/Test/UpstreamTag.hs`, `test/Test/FailedFetch.hs`, `test/Test/CheckPlan.hs`, `test/Test/CLI.hs`, `test/Test/Metrics.hs` and `test/Test/Support.hs`, plus the modules that use its setup or build planner operations.
- **Documentation:** `README.md`, `CONTRIBUTING.md` and a comment in `.config/stan.toml`. `AGENTS.md` does not mention any of this.

## Non-goals

- The apply path that only tests use (`applyOverlay`, `applyPackagePhase1`, `applyDepsAndAssets` and others). It is the next change, together with the step total in `cli-activity` and the message for a package that is ahead of upstream.
- A check in the gate that finds code only tests reach. It needs the apply path gone first.
- New names for `Update.Go.Plan` and `Update.Go.Lanes`, which every ecosystem uses. They are renamed together, after those two changes.
- Reading several versions of one package at the same time.
