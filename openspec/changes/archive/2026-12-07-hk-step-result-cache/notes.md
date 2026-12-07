# Implementation Notes

Observed on hk 2.15.0, 2026-12-07, with the `hk.pkl` from tasks 1.1–1.4. All probe edits were reverted.

## Baseline

- `hk run pre-commit --plan` reports `Run type: check`.
- `HK_CACHE=0 just check`: green, about 64s.
- Then `just check`: every step reran (about 45s). See "HK_CACHE=0 does not record passes".
- Then `just check`: the four workspace steps showed `(passed before, unchanged)` in 0.07s. ormolu and hlint did not run because no modified `.hs` file was selected.

## Probe (a): comment appended to `src/Update/CheckCache.hs`

- Run 1: all six non-preflight steps ran (57.9s, green).
- Run 2: all six showed `(passed before, unchanged)` (0.09s). The preflight ran.
- An earlier attempt used a comment that wasn't ormolu-clean, so ormolu failed. The next run reran ormolu, which confirms that a failed result is not reused.

## Probe (b): only `openspec/changes/hk-step-result-cache/tasks.md` edited

- Kept the probe (a) edit so ormolu and hlint were selected.
- All six showed `(passed before, unchanged)` (0.08s).

## Probe (c): no-op comment appended to `scripts/install-dev-tools`

- All six reran (44.9s, green): ormolu, cabal-build, coverage, hlint, stan, weeder.

## Probe (d): misformatted `cache-probe.hs` staged, then `hk run pre-commit`

- hk stashed 6 unstaged/untracked files. `tools-preflight` passed and `ormolu` failed with `To fix, run: .tools/bin/ormolu --mode inplace cache-probe.hs`. The stash was restored.
- The file was byte-identical afterwards, `git diff --cached` was unchanged, and the unstaged `hk.pkl` and untracked change files were intact.

## HK_CACHE=0 does not record passes

`HK_CACHE=0` turns off both cache lookup and the recording of new passes. `~/.cache/hk/results/` did not exist after the uncached run, and its first markers were written by the following cached run. So an `HK_CACHE=0 just check` followed by a commit runs the full gate again at pre-commit.
