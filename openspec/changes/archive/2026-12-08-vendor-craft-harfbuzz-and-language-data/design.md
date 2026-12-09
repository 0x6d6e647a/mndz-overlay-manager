# Design

## Context

See [the proposal](proposal.md) for the failures. These facts shape the approach:

- `vendorGitSources` runs one throwaway `cargo vendor` per locked git source and moves the wanted packages into `cargo_home/git/<repo>-<commit8>/`. `cargo vendor` outputs only package files, but Cargo leaves the full checkout under the throwaway home's `git/checkouts/` until the step removes it.
- A Cargo directory source reads only the immediate subdirectories of its `directory`.
- `checkVendoredOffline` runs `cargo metadata`, which does not run build scripts. Today only the smoke compile notices a missing file.
- `craft-i18n.rev` differs between apps and between versions of one app. The apps read `CRAFT_I18N_DIR` in their build scripts and embed every `locales/<locale>/<app>.tsv` they find. With `CRAFT_I18N_REQUIRED=1`, finding none is an error.
- `checkCargoPlan` already resolves each craft version's tag commit and fetches its `Cargo.lock` before apply. Reuse uses that result to require the vendored layout.
- Crates releases are named without the Portage revision, so a `-rN` shares its version's tarball.
- `update` writes a new version from the highest non-live ebuild, and refuses an overlay that is ahead of its upstream.

Planning spikes showed:

- With `harfbuzz-f32ed1e5/{src,rust/harfbuzz-subset-sys}` and `directory` set to `harfbuzz-f32ed1e5/rust`, a small crate using wordcraft's lock compiles `harfbuzz-subset-sys` offline. The current layout reproduces the gate error.
- The manager's vendor command leaves a complete harfbuzz checkout at the locked commit, including `src/` and `COPYING`.
- In 14 cached craft tarballs, wordcraft 0.20.1 was the only one whose git packages' build scripts contain a quoted `../` path.

A full wordcraft 0.20.x build has not been tried.

## Goals / Non-Goals

**Goals:**

- Leave upstream's package files, manifests and lock unchanged.
- Report an incomplete tarball while packing, before a smoke container starts.
- Follow each release's own pins with no hand-maintained commit in an ebuild.
- Follow common Gentoo practice for `L10N`.

**Non-Goals:**

- A general model of build script inputs.
- Sharing one language package between apps.

## Decisions

### List the repository files explicitly

A small table in `GitVendor.hs` maps the package name `harfbuzz-subset-sys` to its repository path `rust/harfbuzz-subset-sys` and the extra paths `src` and `COPYING`. When a source has a listed package:

1. Its packages are pruned into `<repo>-<commit8>/rust/` instead of `<repo>-<commit8>/`.
2. The extra paths are copied from the checkout whose directory name is a prefix of the locked commit.
3. `renderSourcesToml` writes the `rust` directory for that source.

The eclass needs no change, because it checks whatever directories `sources.toml` names.

All of `src/` is copied, which is about 1 MB compressed. Copying only the files the compiler reads would save about 0.25 MB but needs a compiler dependency scan.

Alternatives rejected:

- **Infer the files from `build.rs`.** The literal names one `.cc` file, which includes hundreds of others.
- **Keep every full checkout.** harfbuzz alone is 139 MB unpacked, and a directory source cannot describe packages at different depths.
- **Keep the flat layout with `cargo_home/git/src`.** Every source would share that directory, so two revisions would collide.
- **Copy `src/` into the package and edit `build.rs`.** That patches upstream code and its vendored checksum.

### Check build script literals against the staged tree

After pruning a source, the step reads each package's build script, as named in its normalized manifest. It collects string literals that begin with `../`, ignoring comments, and fails if one does not exist relative to the staged package.

Testing for existence, instead of rejecting every such literal, means the listed package needs no exemption. The check then also proves that the table's files are in the right place.

### Pack language data in the same tarball

Language data is staged under `cargo_home/craft-i18n/` before the archive step, next to git vendoring. On the full path the pin is read from the cloned tag. The commit is fetched with the existing commit checkout helper, through the container's command runner.

Only the app's catalogs, the matching `common.tsv` files and `language-data/` are packed. All of `locales/` would add 4 to 5 MB per release, mostly for other apps. `<app>.tsv` is upstream's documented layout, and the language list depends on it anyway.

Alternatives rejected:

- **`SRC_URI` with the commit.** It adds a 12.8 MB distfile and another generated value in the ebuild.
- **A shared package like `media-fonts/craft-fonts`.** The apps pin different commits.

### Carry the language list from the tarball to the ebuild

The stage step returns the catalog locales, and the Cargo result carries them to the ebuild write. On reuse, the list comes from the tarball's member names, using the same `tar -tJf` listing as the layout check. Both paths then share one mapping to Gentoo tags.

The mapping compares names without case against `profiles/desc/l10n.desc` in the managed tree, which `dpoGentooTree` already provides. Only `zh-hans` and `zh-hant` need explicit entries. An unknown locale fails, because silently leaving out a language would be hard to notice.

### Fetch the pin during planning

For craft apps, `checkCargoPlan` also fetches `craft-i18n.rev` at the resolved commit. HTTP 404 means the version has no pin. Any other failure fails the plan, like a lock fetch failure. Reuse consults this result to decide whether a tarball without language data is an error.

A missing `CRAFT_LANGS` is not part of ebuild adequacy. Otherwise `outdated` would report every published version that predates this change.

### Use `CRAFT_LANGS` and a separate eclass function

`mndz-cargo.eclass` turns `CRAFT_LANGS` into `+l10n_<tag>` flags at global scope, so the assignment must precede `inherit`. This is the `CHROMIUM_LANGS` pattern. In the Gentoo tree, 46 of the 49 packages with ten or more language flags build them from a variable.

The flags default to on. Portage clears them when the user sets `L10N`, so a user's choice still applies. Most `l10n` ebuilds default to off, but usually because each language costs a download or a dependency. Here every language is already in the tarball, and the app follows the system locale.

`mndz-cargo_language_data` runs in `src_prepare` and:

1. dies if `${ECARGO_HOME}/craft-i18n` is missing, or its catalogs and `CRAFT_LANGS` disagree;
2. deletes the locale directories whose flags are all off, unless `USE=test` is set;
3. exports `CRAFT_I18N_DIR`;
4. exports `CRAFT_I18N_REQUIRED=1` if at least one locale is left.

It is separate from `mndz-cargo_git_sources` so that an ebuild shows whether it has language support. Exports made in `src_prepare` persist into later phases.

The function does not set `CRAFT_PROOF_EMBED`, so upstream's default proofing set is used. That is about 0.33 MB beyond English, and document language is independent of interface language.

### Keep all languages in test builds

wordcraft's test `the_languages_offered_are_the_embedded_ones_of_the_list` expects either no catalogs or all of them, so a partial selection fails. The alternatives were skipping tests by name, which needs upkeep for three apps, or letting them fail. Keeping all languages with `USE=test` gives the suite what it expects, and an `elog` line explains the override.

### Publish the ebuild fixes first, then run `update`

The font path and `LICENSE` are hand-written lines that `update` copies from the donor. They ship as `-r1` revisions of wordcraft, pdfcraft, deckcraft and designcraft, which reuse their existing tarballs because only ebuild text changes. `BROOT` is the right offset because `craft-fonts` is a `BDEPEND`.

For wordcraft, `0.19.1-r1` declares dictionary licenses that only apply from the next version. That is better than publishing 0.20.x without them. The overlay already has `licenses/SCOWL`, used by photocraft. Its text is from SCOWL 2020.12.07, so it is compared with the notice in the pinned data and extended if a notice is missing. The affix files use Gentoo's `Ispell` license.

pdfcraft 0.23.1 and photocraft 0.24.1 do not get rebuilt tarballs. That would replace published files of the same name, and both have newer upstream versions.

## Risks / Trade-offs

- **wordcraft 0.20.x may fail for another reason after HarfBuzz compiles** → The gate holds the unit and nothing is published. Fix it in this change if it is small, or record it and discuss scope.
- **Upstream moves the crate or its sources** → The vendor step fails and names the missing path.
- **A literal in an unused branch, such as Windows-only code, fails a good build** → None exist in the scanned tarballs. The message names the package and path, and the table can gain an entry.
- **Upstream adds another shared catalog file** → It would be left out of the tarball. Compare `craft-i18n`'s `docs/integration.md` when an app's translations look incomplete.
- **Upstream adds a language Gentoo has no tag for** → The unit fails until the mapping gains an entry.
- **Reuse fails for pdfcraft 0.23.1 and photocraft 0.24.1 if the manager must rewrite them** → Updating both in this change replaces them as the current versions.
- **Changing `L10N` rebuilds a large Rust package** → This is how `l10n_*` flags work. The default of all languages avoids it for most users.
- **`USE=test` overrides `L10N`** → It is off by default and the build output says so.
- **No smoke check covers translations** → Smoke builds leave `L10N` unset, so all languages are selected and `CRAFT_I18N_REQUIRED=1` makes missing data a build failure.

## Migration Plan

1. Land the manager changes with `just check` green.
2. Commit the eclass, license and four `-r1` ebuilds in the overlay. Run both smoke types against the four packages.
3. Push the overlay after the operator confirms.
4. Run `update` for wordcraft, pdfcraft and photocraft after the operator confirms.

A unit that fails its gate is held, and the previous version stays current. If a `-r1` is faulty, publish a further revision. The eclass change has no effect on ebuilds without `CRAFT_LANGS`, so it can stay in place if the manager change is reverted.
