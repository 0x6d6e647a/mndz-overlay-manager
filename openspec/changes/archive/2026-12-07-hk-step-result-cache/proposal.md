# Proposal

## Why

A commit made right after a green `just check` reruns the whole quality pipeline (release build, coverage-dev tests, hlint, stan, weeder) on identical sources. That doubles the gate time on every agent-driven change. HK 2.15.0, the documented minimum, can skip a check that already passed on the same inputs (`cache = true`, `cache_inputs`). The project's `hk.pkl` doesn't use it, and the `pre-commit` hook's `fix = true` would bypass it anyway. hk consults the cache only in check-mode runs; this was confirmed by reproduction on hk 2.15.0.

## What Changes

- **BREAKING (contributor workflow):** the `pre-commit` hook runs check-only (`fix = false`). It no longer formats and restages already-staged Haskell files. An unformatted staged file fails the commit, and the contributor runs `just format` and restages. `stash = "git"` stays, so unstaged hunks are still kept out of what is checked.
- Every quality step except `tools-preflight` opts into hk's step result cache. A step whose inputs are unchanged since it last passed is reported as passed and not rerun, in both `hk check` and `pre-commit`.
- Cache keys cover each step's real inputs:
  - ormolu and hlint key on all Haskell sources plus the tool pin files (`scripts/install-dev-tools`, `cabal.project`).
  - The release build, coverage, stan, and weeder key on a fixed list of top-level source paths: `app/`, `src/`, `test/`, `cbits/`, `data/`, `scripts/`, `.config/`, the package `.cabal` file, and `cabal.project`. Edits to `openspec/` artifacts, top-level Markdown, and the `justfile` don't invalidate them.
- `hk cache clear && just check` is the documented way to force a full run, for example after a GHC upgrade, which no cache input reflects. It records the fresh passes, so a commit right after it stays fast. `HK_CACHE=0` is documented as a one-off run that records no passes.
- `CONTRIBUTING.md` is updated for the new pre-commit behavior, the cache, and the way to force a full run.

## Non-goals

- No change to the steps, their order, their commands, or what makes each one fail.
- No new `just` recipe for a forced run (`hk cache clear && just check` is the entrypoint).
- No GHC version pin in the repository (no `with-compiler:`). A compiler upgrade needs a manual uncached run.
- No change to `hk fix` / `just format` (still formats in place without staging).
- No upstream hk change. A cache-aware fix-mode pre-commit is tracked as an external bug report, not here.
- No caching in CI or across machines; the cache is local to each contributor's HK cache directory.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `git-hooks-quality-gates`:
  - Modified "Blocking quality pipeline": ormolu is format verification only. No pipeline run formats in place.
  - Removed "hk fix does not stage formatted files" (it allowed pre-commit to restage formatted files). It is replaced by two added requirements:
    - "Formatting entrypoints do not stage files" (`hk fix`, `hk check`)
    - "Pre-commit is check-oriented" (no format or restage; unstaged hunks are still stashed)
  - Added "Quality steps reuse passing results", "Reused results are keyed on source and pin files", and "Uncached quality run on demand".

## Impact

- `.config/hk.pkl`: `pre-commit` hook mode, and per-step `cache` / `cache_inputs`.
- `CONTRIBUTING.md`: the pre-commit description in onboarding step 2, the pipeline section, and the troubleshooting rows that mention pre-commit formatting.
- `openspec/specs/git-hooks-quality-gates/spec.md` (via delta).
- Contributors and agents: a commit made right after a green `just check` with no further source changes finishes without rerunning the build, tests, or analyzers. A commit with unformatted staged Haskell now fails instead of being auto-formatted.
- Dependencies: none new. Relies on hk ≥ 2.15.0, already the documented minimum.
