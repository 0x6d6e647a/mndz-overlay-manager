# Design

## Context

See `proposal.md` for motivation. Today one value, resolved `--jobs`, drives four things:

```
resolveJobs (CLI.Parser)  -> (jobs, makeJobs, xzThreads)   defaults: outdated C | update min(2,C) | smoke 1 | gencache C
   |
   +-- outdated: mapConcurrentlyN jobs   (Update.Check.checkOverlayWithDepsPlan)
   +-- update plan: mapConcurrentlyN jobs (Update.Apply.Plan.planPackages, via usdJobs)
   +-- WorkBudget = 2*jobs               (productionDepsPlanOpsWithLatch, called for outdated and update)
   +-- update apply/gate/pack/disk, smoke, gencache (unchanged by this change)
```

`mapConcurrentlyN` is shared by network fan-out (check, plan) and execution fan-out (apply phase 1, smoke groups) and always labels its `slot.wait` spans kind `jobs`. `Invocation` (run header) holds a non-optional `invJobs`.

Measured on recorded runs (see the exploration notes in the change history): the work budget never queued (zero waits over 50ms at budgets 4 and 16) because probing is sequential within a package, so in-flight work never exceeds package slots. The budget is a safety cap, not a throttle. The plan phase is the only place `--jobs` throttles network work.

## Goals / Non-Goals

**Goals:**
- One new global count, `--net-jobs`, that alone bounds check and plan fan-out and sizes the nested work budget.
- Keep the existing option-parsing, validation and resolution structure; `--net-jobs` is one more count resolved once at startup.
- Make run metrics distinguish network waits from execution waits.

**Non-Goals:**
- No redesign of the work budget, the ReadyPool, or apply scheduling.
- No change to how check cache hits or the GitHub rate-limit latch behave.
- No new subcommand-local flags.

## Decisions

### D1. `--net-jobs` is a global count parsed like `--jobs`

Add `optNetJobs :: Maybe Int` to `Options`, parsed with `countParser "net-jobs"` (so the positive-integer error message and bounds are shared). Alternative: a subcommand-local flag on `outdated` and `update`; rejected because `outdated` accepts no local flags beyond `--refresh` and `--exclude`, and the other counts are global.

### D2. Applicability in `validateCounts`

`--jobs` applies to update, smoke and gencache (outdated removed). `--net-jobs` applies to outdated and update. Anything else with an explicit value fails through the existing "does not apply to this command" path before workload setup. Alternative: accept and ignore `--jobs` on `outdated`; rejected because a flag that silently does nothing contradicts the spec's rule on inapplicable flags.

### D3. Resolution returns a record, not a growing tuple

`resolveJobs` currently returns `(jobs, makeJobs, xzThreads)`. Adding a fourth positional `Int` invites ordering mistakes in `Main` and `invocationFor`, so replace the triple with a small `Counts` record (`cJobs`, `cMakeJobs`, `cXzThreads`, `cNetJobs`) exported from `CLI.Parser`, and rename the function `resolveCounts` since it no longer resolves only jobs. Net jobs default to `max 1 processors` for `Outdated` and `Update`, and an explicit `--net-jobs` wins (including above the processor count). Jobs default and tool-count default (`max 1 (cpus div jobs)`) are untouched, so `--jobs` still never influences net jobs. `testResolveJobs` in `test/Test/CLI.hs` destructures the tuple and is updated with it.

### D4. Runtime carries `rtNetJobs`; consumers switch explicitly

`Runtime` gains `rtNetJobs`. In `app/Main.hs`:
- `runOutdated`: the work budget input and `checkOverlayWithDepsPlan` take `rtNetJobs`.
- `runUpdate`: the deps plan ops (work budget) take `rtNetJobs`; `UpdateSpineDeps` gains `usdNetJobs` and `runUpdatePhases` passes it to `planPackages`, while `usdJobs` continues to feed the ReadyPool, disk gate, cargo ops and `aeJobs`.
- `rtJobs` is no longer read for `outdated`. For `outdated` it still resolves to a harmless default; it is not validated, recorded or used.

`PlanEnv.peJobs` is stored but never read today. Rename it `peNetJobs` so the field matches what feeds it (or drop it if hlint/weeder prefers); it must not keep the name `peJobs`.

### D5. Work budget follows net jobs, formula unchanged

`productionDepsPlanOpsWithLatch` and `productionDepsPlanOps` keep their `Int` parameter but are documented and named as net jobs; `newWorkBudget`/`workBudgetCapacity` keep `2 * max 1 n`. Alternatives rejected: `net-jobs` exactly (halves nested headroom and changes an existing scenario for no measured gain); a separate flag (a fourth concurrency flag for a limit that was measured as non-binding).

### D6. `slot.wait` kind for network fan-out

Add a kind-taking variant of the bounded-concurrency helper and make `mapConcurrentlyN` the `jobs` instance of it:

```
mapConcurrentlyKind :: Text -> Metrics -> Int -> (a -> IO b) -> [a] -> IO [b]
mapConcurrentlyN    =  mapConcurrentlyKind "jobs"
```

`Update.Check` and `Update.Apply.Plan` use kind `net`; `Update.Apply` (phase 1) and `Smoke.Run` keep `jobs`. Existing test call sites of `mapConcurrentlyN` are unaffected. Alternative: rename every call site to pass a kind; rejected as churn across many test modules for no behavior gain.

### D7. Run header

Change `Invocation` so `invJobs :: Maybe (Int, Bool)` and add `invNetJobs :: Maybe (Int, Bool)`, matching the existing `invMakeJobs`/`invXzThreads` shape and the shared `settingPairs` emitter (`net_jobs`, `net_jobs_source`). `jobs`/`jobs_source` are emitted only when `Just`: update, smoke, gencache. `net_jobs` is emitted for outdated and update. The `schema` integer stays 1: the change adds fields and omits `jobs` for one command, and the schema requirement already treats added attributes as non-breaking. Tests that build `Invocation` literals are updated.

### D8. Docs

`README.md` global options table: add `--net-jobs N`, remove outdated from `--jobs`, and change the three examples that pass `--jobs` to `outdated` (the build/run note `just run --jobs 4 outdated crush`, the global-options intro `mndz-overlay-manager --jobs 4 outdated`, and the verbose example `just run -v --jobs 4 outdated`) to `--net-jobs`. `--help` footers in `CLI.Parser` change in step. Per `project-docs`, README is updated in the same change; CONTRIBUTING and AGENTS are not affected.

### D9. Purpose line of `cli-concurrency`

The main spec's Purpose names `--jobs` as the pool for "concurrent check and apply paths". A delta cannot change a Purpose, so the main spec's Purpose is edited directly when the delta is synced (task 5.2), to name both `--jobs` and `--net-jobs`.

## Risks / Trade-offs

- **Breaking `--jobs` on `outdated`** → Usage error names the flag and command, so stale scripts fail at once rather than silently changing behavior. README examples are updated.
- **More concurrent GitHub requests during `update` planning (default 2 → CPUs)** → `outdated` already ran at CPU count against the same API, and the GitHub latch aborts the plan on rate-limit; operators can lower `--net-jobs`.
- **Scenario names keep "jobs" wording** (`Work budget scales with jobs`, `Single job still allows nested overlap`) → The validator matches MODIFIED scenarios by name and requires every existing name; content is updated to net jobs. A later cleanup can rename them.
- **Metrics consumers that read `jobs` unconditionally** → `outdated` runs no longer carry it. Ad hoc analysis scripts must treat `jobs` as optional and read `net_jobs` for outdated and update plan waits (kind `net`).
- **Expected gain is modest**: roughly 30–45s per cold-cache `update`, none when the check cache is warm; mutate dominates wall time.
