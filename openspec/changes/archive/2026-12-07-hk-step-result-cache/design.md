# Design

## Context

See proposal.md, "Why".

`.config/hk.pkl` has one `linters` mapping that three hooks share: `pre-commit` (`fix = true`, `stash = "git"`), `check`, and `fix` (a subset: preflight and ormolu). Only `ormolu` defines a `fix` command. The other steps are check-only. Four of them (`cabal-build`, `coverage`, `stan`, `weeder`) are `exclusive` workspace steps that take no `{{files}}`.

The design depends on these facts about hk 2.15.0. They were read from its source and confirmed with a scratch-repo reproduction on 2026-12-07.

- A step with `cache = true` records an empty marker under `HK_CACHE_DIR/results/<key>` after its check exits 0. A later run with the same key skips the step and shows "(passed before, unchanged)". Entries expire after 14 days of disuse, and at most 2000 are kept.
- The key is a SHA-256 over:
  - the hk version, step name, rendered command, and working directory
  - the step's `env`, `shell`, and `stdin`
  - the contents of the job's files, or, when `cache_inputs` is set, of every tracked or untracked non-ignored file those globs match.

  Ignored files are never part of the key. A pass is recorded only if the key is unchanged when the step finishes.
- The cache is consulted only when the job's run type is `Check`. In a hook with `fix = true`, every job runs as `Fix`, including check-only steps that fall back to their `check` command, so those steps are never skipped. `check_first = true` doesn't change that.
- `cache_inputs` globs are positive-only (globset), with no `!` exclusion, and a list that matches no file is treated as uncacheable.
- `HK_CACHE=0` turns the cache off for that invocation, for both lookup and recording. An uncached run leaves no pass behind, so the next cached run repeats the work. (Observed during apply; see notes.md.)
- `hk cache clear` deletes the whole HK cache directory (step results for every repository, plus hk's config cache), so the next cached run misses and records fresh passes.

Every build output the steps write (`dist/`, `dist-newstyle/`, `coverage/`, `*.tix`, `.hie/`, `.tools/`) is git-ignored, so a step's own output never changes its key.

## Goals / Non-Goals

**Goals:**
- A commit made right after a green `just check`, with no input changes, completes without rerunning the build, the tests, or the analyzers.
- A reused pass is never wrong for any input the repository tracks.

**Non-Goals:**
- Sharing results across machines or with CI.
- Detecting toolchain changes that leave no trace in tracked files (a GHC upgrade, a rebuilt `.tools/bin` binary with the same pin).
- Getting pre-commit auto-format back. That waits on an upstream hk change, tracked outside the repository.

## Decisions

### D1. `pre-commit` becomes `fix = false`

hk consults the cache only for check-mode jobs, so a fix-mode pre-commit can never skip. `stash = "git"` stays, so the checks see exactly the staged content. The `fix` hook (`just format`) is unchanged.

*Alternatives:*
- Keep `fix = true` and wait for upstream. No benefit until hk changes.
- `check_first = true`. Tested; it has no effect on check-only steps.
- A custom two-hook git script. Not allowed by the project's no-parallel-hook-stack rule.

### D2. `cache = true` on every step except `tools-preflight`

The preflight takes almost no time, and its job is to catch a tool that disappeared from `.tools/bin` (which is ignored, so it's never in any key). It has to run every time.

### D3. Two `cache_inputs` lists, defined once as `local` values in `hk.pkl`

- `toolPins = List("scripts/install-dev-tools", "cabal.project")`
- Format and lint (`ormolu`, `hlint`): `List("**/*.hs") + toolPins`. Setting `cache_inputs` makes the key independent of which `.hs` files the hook selected. Without it, `hk check` (modified files) and `pre-commit` (staged files) can pick different sets and miss each other's results. The rendered `{{files}}` command is still part of the key, so the two runs share a key only when they select the same files. That holds in the target case, where everything that was checked is committed.
- Workspace steps (`cabal-build`, `coverage`, `stan`, `weeder`): `List("{app,src,test,cbits,data,scripts,.config}/**", "*.cabal", "cabal.project")`. All four share this one list, so a change that reruns the build also reruns stan and weeder, and they don't read HIE from an older tree.

*Alternatives:*
- `**/*`. Rejected: ticking a box in `openspec/changes/*/tasks.md` after the gate passes would invalidate everything, and that is the normal agent workflow.
- A curated list per step. Rejected as fragile.
- Exclusion globs. Not supported by hk.

### D4. Key the tool pins, not the tool binaries

`.tools/bin` is ignored, so hk can't hash the binaries. The pin files change whenever a tool version changes (AGENTS rule 7 keeps them in sync). The workspace list already contains both pin files, through `scripts/**` and `cabal.project`.

### D5. Forced full runs clear the cache

The forced full run is `hk cache clear && just check`, with no new recipe. It reruns every step and records the passes, so a commit right after it is still fast. CONTRIBUTING documents it and names a GHC upgrade as the main reason to use it. It also documents `HK_CACHE=0 just check` as a one-off run that records nothing, for a diagnostic run that shouldn't touch the cache.

*Alternatives:*
- `HK_CACHE=0` as the only override. Rejected after apply showed it doesn't record passes: a forced run followed by a commit would run the full gate twice.
- A `just` recipe wrapping the clear. Not needed for a two-command line.

## Risks / Trade-offs

- [A new top-level source directory is added and not put in the workspace list, so changes there can reuse a stale pass] → The list lives next to the steps in `hk.pkl` with a comment saying to keep it in step with the `.cabal` file's source directories. CONTRIBUTING mentions it in the pipeline section.
- [A GHC or system library upgrade leaves results reused that should rerun] → `hk cache clear && just check` is documented. The 14-day expiry limits how long a stale result can last.
- [A flaky test that passed once keeps being reused, hiding the flakiness] → Accepted. Any input change, `hk cache clear`, or `HK_CACHE=0` reruns it.
- [`hk cache clear` also drops cached passes for other repositories using hk] → Accepted. They only cost one extra run each, and CONTRIBUTING says so.
- [`cabal-build` is skipped but `dist/release` was deleted, so a stan or weeder run that misses the cache reads missing HIE] → All four share one input list, so stan and weeder miss only when the build misses too. The one remaining case is deleting `dist/release` by hand with nothing else changed. Then all four are reused, which is still correct for the sources, and the next real change rebuilds. AGENTS rule 6's `rm -rf dist/release && just build-release` path rebuilds explicitly anyway.
- [Contributors used to pre-commit auto-format now see a failed commit] → The failure output names ormolu, and CONTRIBUTING points to `just format`. Agents already run `just check` first.
- [The build's embedded git revision (`Build.GitRev`) is stale in a reused `dist/release`] → The gate's pass or fail doesn't depend on the revision, and `dist/release` isn't shipped from the hook. CONTRIBUTING already notes how the revision can go stale.

## Migration Plan

1. Land the `hk.pkl` and CONTRIBUTING change. Existing hook installs pick it up without `hk install`, because hk reads `.config/hk.pkl` at run time.
2. Rollback: revert the commit. The cache entries left behind are harmless and expire after 14 days, or `hk cache clear` removes them.
