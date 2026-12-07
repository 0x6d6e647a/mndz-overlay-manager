# Tasks

## 1. Hook configuration (`.config/hk.pkl`)

- [x] 1.1 Set the `pre-commit` hook to `fix = false`, keeping `stash = "git"` and the shared `linters` steps. Update the `fix` hook comment that mentions pre-commit restaging. Verify: `hk validate` passes, and `hk run pre-commit --plan` reports run type `check`.
- [x] 1.2 Add `local` cache input lists next to the existing locals, with comments:
  - `toolPins = List("scripts/install-dev-tools", "cabal.project")`
  - `hsCacheInputs = List("**/*.hs") + toolPins`
  - `workspaceCacheInputs = List("{app,src,test,cbits,data,scripts,.config}/**", "*.cabal", "cabal.project")`

  The workspace list's comment says to keep it in step with the `.cabal` source directories and `data/` usage. Verify: `hk validate` passes.
- [x] 1.3 Add `cache = true` and `cache_inputs = hsCacheInputs` to `ormolu` and `hlint`. Verify: two consecutive `just check` runs; the second shows "(passed before, unchanged)" for ormolu and hlint.
- [x] 1.4 Add `cache = true` and `cache_inputs = workspaceCacheInputs` to `cabal-build`, `coverage`, `stan`, and `weeder`. Leave `tools-preflight` uncached. Verify: a cache-enabled `just check` is green, then the next `just check` shows every selected non-preflight step as "(passed before, unchanged)" and the preflight runs. ormolu and hlint are selected only when a modified `.hs` file exists. An `HK_CACHE=0` run records no passes, so it can't seed this check (see notes.md).
- [x] 1.5 Check that the cache invalidates and reuses as specified. Record the observed step output in the change notes or commit body. Revert every probe edit afterwards.
  - (a) Append a comment line to a `src/` module: the next `just check` reruns all six.
  - (b) Edit only `openspec/changes/hk-step-result-cache/tasks.md`: the workspace steps and ormolu/hlint are reused.
  - (c) Touch `scripts/install-dev-tools` with a no-op comment: ormolu, hlint, and the workspace steps rerun.
  - (d) Stage a deliberately misformatted `.hs` file and run `hk run pre-commit`: it fails on ormolu, the file is not rewritten, and `git diff --cached` is unchanged.

## 2. Contributor documentation (`CONTRIBUTING.md`)

- [x] 2.1 Rewrite onboarding step 2's pre-commit sentence: pre-commit runs the same gates check-only, does not format or restage, and still stashes unstaged hunks. Verify: the sentence matches the "Pre-commit is check-oriented" requirement.
- [x] 2.2 In "Full quality pipeline (blocking)":
  - Change the Format row so `--mode inplace` is attributed to `just format` only.
  - Add a short "Reused results" paragraph: a step that passed on unchanged inputs shows "(passed before, unchanged)"; what each step class keys on, including the top-level path list and the reminder to extend it for a new source directory; `hk cache clear && just check` forces a full run and records it, needed after a GHC upgrade (it also drops cached results for other hk repositories); `HK_CACHE=0 just check` runs everything but records nothing.

  Verify: every command in the paragraph runs as written.
- [x] 2.3 In "If a hook or gate fails", add a row for "pre-commit fails on ormolu" (`just format`, restage, commit again). Add a row for a suspected stale reused pass (`hk cache clear && just check`). Verify: `grep -n -i "restage\|inplace\|pre-commit" CONTRIBUTING.md README.md AGENTS.md` shows no statement that pre-commit formats or restages.

## 3. Integration

- [x] 3.1 `openspec validate hk-step-result-cache --strict` passes.
- [x] 3.2 End-to-end commit check. With the change's edits staged and no unstaged edits, run `hk cache clear && just check` until green, then commit without `--no-verify`. Verify that the pre-commit output shows "(passed before, unchanged)" for every selected step (the build, coverage, stan, and weeder; ormolu and hlint too when `.hs` files are staged), and that the commit takes seconds rather than a full gate run.

## Workflow follow-up

- Archive and commit the change with `/mndz-openspec-finish` once the tasks are done.
- If hk upstream later consults the cache for check-only steps in fix runs, see the wiki bug report `bugs/hk/step-cache-ignored-in-fix-runs.typ` for the follow-up (consider getting pre-commit `fix = true` back).
