# Design

## Context

`Update.Spine.runUpdatePhases` passes `usdNetJobs` to `planPackages` and to the Cargo plan check, and `usdJobs` only to the apply phase. The behavior already matches `cli-concurrency`, `update-apply`, `cli-help`, the README and the help text; only the `update-command` plan-phase requirement disagrees. See proposal.md for motivation.

Test coverage today: the `CheckPlan` case "net jobs bound planning independent of jobs" calls `planPackages` with `netJobs` supplied directly, so it cannot see how `Update.Spine` chooses that value. The `Waves` harness (`baseSpine`) takes one `jobs` argument and assigns it to both `usdJobs` and `usdNetJobs`, so no `runUpdatePhases` test can distinguish the two limits. The nested Go work budget is built from net jobs by the caller of the deps plan operations, outside `Update.Spine`.

## Goals / Non-Goals

**Goals:**

- One requirement in `update-command` that agrees with the other specs on which flag bounds planning.
- A test at the `runUpdatePhases` entry point that fails if the two limits are wired the wrong way round.

**Non-Goals:**

- Any production code change.
- Observing the nested work budget from `runUpdatePhases`.
- Editing README, CONTRIBUTING, AGENTS, help text or specs other than `update-command`.

## Decisions

**Delta scope: modify the plan-phase requirement only.** `cli-concurrency` owns the contract, so the new sentence points to it for options, config keys and defaults instead of restating them. The requirement mentions the nested work budget and the ebuild-exclusion boundary only as pointers, and states no ordering among equivalent plan jobs. Alternatives: add an `update-command` scenario for `--jobs 1 --net-jobs 4`, or edit `cli-concurrency` and `update-apply`. Both duplicate scenarios and statements that already exist.

**Test at the entry point.** Add a `Waves` test that runs `runUpdatePhases` over the two-package fixture with a fetcher that records its peak number of simultaneous callers. It uses a harness variant (or record override on top of `baseSpine`) that sets `usdJobs` and `usdNetJobs` independently:

- `usdJobs = 1`, `usdNetJobs = 2` → peak concurrent plans is 2.
- `usdJobs = 2`, `usdNetJobs = 1` → peak concurrent plans is 1.

Two packages separate the two limits, because 1 versus 2 is observable and a swapped wiring flips both results. The peak-tracking fetcher already exists in `CheckPlan`; reuse it through a shared test-support location rather than duplicating it. The existing `CheckPlan` case runs first as the focused regression check. Alternatives: only run the existing case (cannot catch a wiring regression), or refactor planning to take only the deps record (production change, out of scope).

**No budget assertion at this level.** `cli-concurrency` already specifies the 2× budget and its tests own it.

**No documentation edits.** The audit found README lines on `--net-jobs` and planning, `CLI/Parser.hs` help text and the `cli-help` spec consistent with the contract, and CONTRIBUTING and AGENTS silent on the flags. `project-docs` therefore requires no update.

## Risks / Trade-offs

- [Timing-based peak measurement is flaky] → Reuse the existing fetcher pattern, which holds each call open long enough that overlap is deterministic for the expected peaks, and assert exact peaks only for the cases where the limit is the binding constraint.
- [Run continues into apply after plan, which can be slow or need extra stubs] → The fixture's second package soft-fails or hard-fails at latest fetch; the test only reads the recorded peak and discards the result. If the apply phase needs stubs to terminate, reuse the ones the neighboring `runUpdatePhases` tests already install.
- [Shared helper moves a symbol between test modules] → Keep the change to moving or exporting `peakFetcher`; weeder and stan run in `just check` and will flag unused exports.
