# Tasks

## 1. Plan and expand languages-off runs

- [x] 1.1 Confirm that `guard-moved-upstream-tags`, `install-ralph-tui-runtime`, `fix-concurrent-run-sweep` and `fix-prefix-cmake-language-server` are archived. Compare each MODIFIED requirement in this change with its current text under `openspec/specs/`, and rebase any that moved. Verify that the only differences are the ones this change intends and that `openspec validate smoke-language-flags-off --strict` passes.
- [x] 1.2 In `src/Smoke/Plan.hs`, recognize language flags from the ebuild text and mark the ebuild's runs: the tilde run of two, or the only run. Verify with tests in `test/Test/SmokePlan.hs` for `CRAFT_LANGS`, an empty `CRAFT_LANGS`, a direct `l10n_` flag, a comment, no flags, two ceilings, one ceiling, and an ebuild that serves no lane.
- [x] 1.3 Replace `expandTypes` in `src/Smoke/Run.hs` and `typed` in `src/Update/Gate/Session.hs` with one shared function that sets the languages-off state per type and adds the extra native run. Verify with tests for the order and state of every run for one and two ceilings under `--type all`, `native` and `prefix`, and that packages without flags expand as before.
- [x] 1.4 Verify with tests in `test/Test/Gate.hs` that a PV gate and a prune gate perform the languages-off run, that its failure fails the gate, and that no prefix run of that lane starts after it fails.

## 2. Run settings and labels

- [x] 2.1 In `src/Smoke/Container.hs`, add `<category>/<package> L10N: -*` to the run's `package.use` file when languages are off, next to the definition's own lines. Verify with tests in `test/Test/SmokeContainer.hs` that the line is present only for that run, also for a definition with no `package.use` lines, and that `make.conf` does not change.
- [x] 2.2 Add `(languages off)` to `runLabel` and a matching suffix to `runSlug`. Verify with tests for the result line, the label of a run without a lane, the gate record, and distinct container names and log directories for the two native runs of one lane.
- [x] 2.3 Update the `smoke` section (runs, output and environment) and the gate description in `README.md`. Verify that the quoted label matches the program's output and that the text covers the `project-docs` requirement for runs.
- [x] 2.4 Run `just check`. Verify that it passes.

## 3. Show the failure on cadcraft

- [x] 3.1 With the published eclass unchanged, run `just run smoke --type native media-gfx/cadcraft`. Verify that the plain run passes, that the run labeled `(languages off)` ends with `fail: build`, that Portage enables no `l10n_*` flag with that run's `package.use` line (`emerge -pv` in the smoke image, because `build.log` does not list USE flags), and that the log names the missing `locales/zh-hans/cadcraft.tsv`. If it fails for another reason, stop and update the design.

## 4. Fix the eclass

Make the overlay edits in the sibling `mndz-overlay` repository. Do not run `update` for cadcraft until 4.6 is done.

- [x] 4.1 Make `mndz-cargo_language_data` in `eclass/mndz-cargo.eclass` keep an unselected catalog when a `build.rs` under `${S}` contains `locales/<locale>/`, and name it with `einfo`. Update the eclass documentation. Verify with a scratch ebuild and a small data tree that `L10N` unset, `en`, `de` and `de` with `USE=test` keep the expected catalogs, with and without a fixed path, and that `CRAFT_I18N_REQUIRED` is exported only when a language is selected.
- [x] 4.2 Update the craft app paragraph of `README.md` to describe kept catalogs. Verify that the quoted message matches the eclass.
- [x] 4.3 Run `just run smoke media-gfx/cadcraft` against the edited worktree. Verify that all four runs pass and that the languages-off `build.log` names the kept `zh-hans` catalog.
- [x] 4.4 Run `just run smoke --type native app-office/designcraft app-office/wordcraft app-text/pdfcraft media-gfx/photocraft`. Verify that every run passes and that no languages-off `build.log` reports a kept catalog.
- [x] 4.5 Commit the eclass in the overlay after the operator confirms, with nothing else staged. Have the operator run `just run gencache --force` for the 13 packages that inherit `mndz-cargo`, because signing needs their terminal. Verify that the recorded eclass checksum in each of their md5-cache entries matches `md5sum eclass/mndz-cargo.eclass`.
- [x] 4.6 Push the overlay after the operator confirms. Verify that the overlay branch matches its upstream.

## 5. Final checks

- [x] 5.1 Run `openspec validate smoke-language-flags-off --strict` and `just check`. Verify that both pass.

## Workflow follow-up

- The operator syncs the overlay, removes any `media-gfx/cadcraft l10n_zh-CN` line from `package.use`, and emerges cadcraft 0.22.1 with `L10N="en en-US"`.
- At archive, sync the deltas into the living specs.
