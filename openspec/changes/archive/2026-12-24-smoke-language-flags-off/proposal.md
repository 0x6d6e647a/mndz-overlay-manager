# Proposal

## Why

`media-gfx/cadcraft` 0.22.1 passed every smoke run and then failed to build on a system with `L10N="en en-US"`. Its build script always reads the packed Simplified Chinese catalog to check one label, and `mndz-cargo.eclass` had deleted that catalog because its flag was off.

Smoke never sets `L10N`, so it only builds with every language on. It cannot catch this failure in any of the five packages that have language flags.

## What Changes

**Smoke and the update gate**

- Build each overlay ebuild that has language flags with all of them off in one native run. When the ebuild has a plain and a testing lane, the native testing run is that run. When it has one lane, an extra native run is added.
- Keep all languages on in the other native run and in every prefix run.
- Mark the run `(languages off)` in result lines, progress rows, held entries, metrics, container names and log directories.
- Recognize an ebuild with language flags from its text, so a package that gains flags later is covered without a manager change.

**Overlay eclass**

- Make `mndz-cargo_language_data` keep a catalog that one of the app's build scripts names by a fixed path, even when its flag is off. The rule stops applying by itself when upstream drops the path.
- Publish no new ebuild revision. The published cadcraft 0.22.1 builds once the eclass is fixed.

The smoke work lands first, so that the new run is seen failing on cadcraft before the eclass is fixed.

## Non-goals

- Making cadcraft's language flags select its languages. It compiles its translations from its own source tree, so the flags have no effect until upstream uses the shared catalogs.
- Testing a partial selection, such as German only.
- Turning languages off in prefix runs.
- Adding language flags to packages that have none, such as `grok-bot-bin`.
- Checking translated text in a running app.
- An option to skip the languages-off run.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `smoke-command`: which ebuilds get a languages-off run, where it falls in the run order, and how it is labeled.
- `smoke-environment`: how a languages-off run turns the flags off.
- `smoke-checks`: a definition's `package.use` lines are no longer the only ones a run can have.
- `update-smoke-gate`: a gate includes the languages-off run.
- `craft-language-data`: a catalog can stay when its flag is off, and flags do not affect languages an app compiles in from its own source.
- `project-docs`: the README describes the languages-off run and the kept catalogs.

## Impact

- **Manager:** `src/Smoke/Plan.hs`, `src/Smoke/Run.hs`, `src/Smoke/Container.hs`, `src/Update/Gate/Session.hs`, their tests, and `README.md`.
- **Overlay (sibling `mndz-overlay` repository):** `eclass/mndz-cargo.eclass`, and the md5-cache of the 13 packages that inherit it.
- **Packages covered now:** wordcraft, designcraft, pdfcraft, photocraft and cadcraft. deckcraft is likely next, because its upstream branch already embeds the shared catalogs.
- **Gate time:** no extra run for an ebuild with two lanes, which all five had in every gate measured since December 8. A few crates compile twice because their inputs differ. An ebuild with one lane gains one native run.
- **Between the two parts:** cadcraft's gate fails until the eclass fix is in the overlay.
- **Order:** this change is applied after `guard-moved-upstream-tags`, `install-ralph-tui-runtime`, `fix-concurrent-run-sweep` and `fix-prefix-cmake-language-server`.
- **CLI and configuration:** no new options or keys.
