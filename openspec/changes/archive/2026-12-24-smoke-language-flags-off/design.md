# Design

## Context

See [the proposal](proposal.md) for the failure. These facts shape the approach:

- `planSmokeRuns` and `planPvRuns` return type-independent items. `expandTypes` in `Smoke.Run` and `typed` in `Update.Gate.Session` then each repeat every item per smoke type.
- `runLabel` feeds result lines, progress rows, gate records and metrics. `runSlug` feeds container names and log directories.
- The planner already has each ebuild's text, which it reads for runtime floors.
- `mndz-cargo.eclass` adds the `l10n_*` flags from `CRAFT_LANGS`, so an ebuild's own text contains `CRAFT_LANGS=` but no `l10n_`.
- `mndz-cargo_language_data` exports `CRAFT_I18N_DIR` always, and `CRAFT_I18N_REQUIRED=1` only when a language is selected.

Spikes during planning showed:

- cadcraft's compiled build script fails with no catalogs and with only the German one. It passes with only `zh-hans`, whether or not `CRAFT_I18N_REQUIRED=1` is set.
- The catalog code from the build scripts of designcraft, wordcraft, pdfcraft and photocraft embeds 0, 1 and all catalogs correctly when given none, German only and all.
- `locales/zh-hans/` in cadcraft is the only fixed catalog path in the build scripts of these five apps, both in the packaged versions and on upstream's default branches. deckcraft's default branch has none.
- The `package.use` line `media-gfx/photocraft L10N: -*` turns off all 36 of its flags and affects no other package.
- A fully cached native run of these apps took 12 to 30 minutes per lane, because linking and proc-macro crates are not cached.

A full cadcraft build with only `zh-hans` has not been tried.

## Goals / Non-Goals

**Goals:**

- Build both extremes, all languages and none, on the native type.
- Add no run when an ebuild already has two lanes.
- Need no per-package list in the manager or the eclass.

**Non-Goals:**

- A general mechanism for testing USE flag combinations.
- Understanding build scripts beyond finding a fixed path.

## Decisions

### Use the native testing lane

The planner marks each run of an ebuild with language flags. With a plain and a testing run, the testing run is marked to turn languages off in native. With one run, whatever its lane, that run is marked to be repeated in native with languages off.

Alternatives rejected:

- **The prefix runs.** A failure there could come from the prefix or from the languages, and native is what most users build.
- **An extra native run for every lane.** The gate and the prune gate would each repeat it, which adds up to about two hours to a photocraft update.
- **Scanning build scripts instead of building.** It finds only known patterns.

Native no longer builds all languages with the testing runtime. The prefix testing run still does.

### Expand types in one place

The languages-off choice depends on the smoke type, so it cannot be a property of a type-independent item alone. One shared function replaces `expandTypes` and `typed`. It turns planned items and the selected types into the ordered list of typed runs, and sets the languages-off state of each. `smoke` and the gate therefore cannot differ.

For a single-lane ebuild the order is native, native with languages off, prefix. In a gate, a language failure then stops the unit before the slower prefix run. With `--type prefix`, no languages-off run exists.

### Recognize flags from the ebuild text

An ebuild has language flags when a line that is not a comment assigns a non-empty `CRAFT_LANGS` or contains `l10n_`. Today this selects exactly the five apps.

Alternatives rejected:

- **A package list.** It goes stale when another app gains flags.
- **`IUSE` from md5-cache.** It is authoritative, but standalone `smoke` tests uncommitted ebuilds whose cache entry can be missing or old.

### Turn the flags off with `package.use`

The run adds `<category>/<package> L10N: -*` to the `package.use` file it already writes. A global `L10N` in `make.conf` would also change dependencies and make their binary packages unusable.

All flags are turned off rather than leaving one on. That removes the most catalogs, matches the reported system, and does not assume that an app has a particular language. The plain lane already covers the strict mode that `CRAFT_I18N_REQUIRED=1` selects.

### Keep a separate label

`(languages off)` follows the lane label, or stands alone when there is no lane. It becomes part of `runLabel`, so every consumer shows it. `runSlug` gains a matching suffix, because a single-lane ebuild would otherwise have two native runs with the same container name and log directory.

### Let the eclass find the catalogs a build script names

Before deleting a catalog, `mndz-cargo_language_data` searches the `build.rs` files under `${S}` for the text `locales/<locale>/`. A match keeps the catalog and prints an `einfo` line naming it. Whether `CRAFT_I18N_REQUIRED=1` is exported still depends only on the selected languages.

Alternatives rejected:

- **Remove cadcraft's flags.** This is more honest about what they do, but the manager would need an exception that has to be removed when upstream starts to use the shared catalogs.
- **Always keep `zh-hans`, or list kept catalogs in the ebuild.** Both need a manual change when upstream's check changes.
- **Patch cadcraft.** It needs maintenance for every release.

A comment that contains such a path also matches. The only effect is that one unselected language may be compiled in.

## Risks / Trade-offs

- **A build script assembles the path at run time, or has a name other than `build.rs`** → The search misses it, and the languages-off run fails before publication.
- **An app that embeds catalogs also names one by a fixed path** → That language is compiled in even when its flag is off. The `einfo` line says so.
- **cadcraft's 19 flags still have no effect on its languages** → Accepted. They start to work if upstream embeds the shared catalogs.
- **A failure in the languages-off run could be a runtime problem, because it uses the testing lane** → The prefix testing run has the same ceiling with all languages, and the label shows which run failed.
- **A future eclass adds flags without `CRAFT_LANGS` or `l10n_` in the ebuild** → That package gets no languages-off run until the rule is extended.
- **Another open change alters a requirement that this change modifies** → Task 1.1 compares the deltas with the living specs before any code is written.

## Migration Plan

1. Apply this change after the four open changes are archived.
2. Land the manager work. Run native smoke on cadcraft with the published eclass, and confirm that the languages-off run fails on the missing `zh-hans` catalog.
3. Fix the eclass in the overlay worktree. Smoke reads the worktree, so the fix can be tested before it is committed.
4. Commit the eclass and regenerate the md5-cache of the inheriting packages, then push after the operator confirms.

Do not run `update` for cadcraft between steps 2 and 4. Until step 4, a system with a limited `L10N` can set `media-gfx/cadcraft l10n_zh-CN` in `package.use`.

To roll back, revert the eclass commit and regenerate the cache again. The manager part can be reverted separately.
