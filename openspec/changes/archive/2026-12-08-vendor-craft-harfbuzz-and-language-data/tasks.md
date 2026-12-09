# Tasks

## 1. Repository files for git packages

- [x] 1.1 Add the repository file table to `src/Update/Cargo/GitVendor.hs` with the `harfbuzz-subset-sys` entry. Prune a listed package's source into its repository parent directory, copy the extra paths from the Cargo checkout of the locked commit, and write that directory in `sources.toml`. Extend the fake vendor runner in `test/Test/GitVendor.hs` to create a checkout. Verify with tests for the HarfBuzz layout, the `sources.toml` entry, and an unchanged flat layout for other sources.
- [x] 1.2 Fail with `cargo git vendor failed:`, the git source and the path when the checkout lacks the package path or an extra path. Verify with one test per missing path.
- [x] 1.3 Check each vendored build script for `../` string literals that do not exist relative to the staged package, ignoring comments. Verify with tests for an unlisted package that fails, the listed package that passes, a comment that is ignored, and a build script with a custom name in its manifest.
- [x] 1.4 Describe the HarfBuzz layout and the build script check in the craft app paragraph of `README.md`. Verify that the quoted message matches the code.

## 2. Language data in the crates tarball

- [x] 2.1 Stage the pinned `craft-i18n` files under `cargo_home/craft-i18n/` before the archive step, for craft apps whose tag has a `craft-i18n.rev`. Return the catalog locales in the Cargo result. Verify with tests that the tarball has the app's catalogs, their `common.tsv` files, `language-data/` and the license files, that it has no other app's catalogs, and that an unpinned app has no `craft-i18n` directory.
- [x] 2.2 Fail with `craft language data failed:` for an invalid pin, a failed fetch, no catalog for the app, or a missing `language-data/`. Verify with one test per cause.
- [x] 2.3 Map catalog locales to Gentoo tags using `profiles/desc/l10n.desc` from the managed tree, with entries for `zh-hans` and `zh-hant`. Verify with tests for `pt-br`, `sr-latn`, both Chinese catalogs and an unknown locale.

## 3. Ebuild rewrite and reuse

- [x] 3.1 Extend the craft hook in `src/Update/EbuildEdit.hs` to write `CRAFT_LANGS` before `inherit` and to call `mndz-cargo_language_data` after `mndz-cargo_git_sources`. Remove both when the version has no language data. Verify with tests for a first insertion, a changed list, a repeated rewrite with no further change, removal, and an unchanged `IUSE`.
- [x] 3.2 Fetch `craft-i18n.rev` for craft apps in `checkCargoPlan`, treating HTTP 404 as no pin and any other error as a plan failure. Pass the result to apply. Verify with tests for a pin, a 404 and another error, and that non-craft packages make no extra request.
- [x] 3.3 On reuse, take the locales from the tarball listing, and hard-fail before mutation when a pinned version's tarball has no catalogs for the app. Verify with tests for a release with data, a release without it, and an unpinned version.
- [x] 3.4 Verify with a test that a committed craft ebuild without `CRAFT_LANGS` is not a gap for `outdated` or `update`.
- [x] 3.5 Document the language data, `CRAFT_LANGS`, the failure message and the reuse rule in `README.md`. Verify that the quoted messages match the code.
- [x] 3.6 Run `openspec validate vendor-craft-harfbuzz-and-language-data --strict` and `just check`. Verify that both pass.

## 4. Overlay eclass and revisions

Complete these steps in the sibling `mndz-overlay` repository.

- [x] 4.1 Add the `CRAFT_LANGS` flags and `mndz-cargo_language_data` to `eclass/mndz-cargo.eclass`, with eclass documentation. Verify with a scratch ebuild and a small data tree that `L10N` unset, `de`, `zh-HK`, `en`, and `de` with `USE=test` each keep the expected locales and set the expected variables. Also verify that missing data and an unlisted catalog die.
- [x] 4.2 Compare `licenses/SCOWL` with the `LICENCE-SCOWL.txt` files at wordcraft's pinned commit, and add any missing notice. Verify that the file covers the Kevin Atkinson and Benjamin Titze notices.
- [x] 4.3 Publish wordcraft `0.19.1-r1`, pdfcraft `0.23.1-r1`, deckcraft `0.20.0-r1` and designcraft `0.22.0-r1` with `CRAFT_FONTS_DIR="${BROOT}/usr/share/craft-fonts"`. In wordcraft, also add the proofing data licenses and replace the outdated `assets/hyphenation` comment. Regenerate Manifests and md5-cache. Verify that the diff contains only these packages, the eclass, the license and cache entries, and that the Manifest `DIST` lines are unchanged.
- [x] 4.4 Commit the eclass and license, then each revision, after the operator confirms. Run `just run smoke --type all` in the manager for the four packages. Verify that the native and prefix runs pass.
- [x] 4.5 Push the overlay commits after the operator confirms. Verify that the overlay branch matches its upstream.

## 5. Publish the new versions

- [x] 5.1 Run `just run update app-office/wordcraft` after the operator confirms. Verify that 0.20.2, or the newer version `update` selects, passes the native and prefix gates and that its overlay commit is pushed.
- [x] 5.2 Run `just run update app-text/pdfcraft media-gfx/photocraft` after the operator confirms. Verify that both new versions pass the native and prefix gates and that their overlay commits are pushed.
- [x] 5.3 Inspect the three published ebuilds and tarballs. Verify that `CRAFT_LANGS` matches the packed catalogs, that the hooks are in order, that wordcraft's tarball has the HarfBuzz sources, and that wordcraft's `LICENSE` includes `SCOWL` and `Ispell`.
- [x] 5.4 Build the published wordcraft in a scratch container with `L10N="de"` and again with `L10N="en"`. Verify that both builds succeed, that the first embeds only the German catalog, and that the second embeds none.

## 6. Upstream request

- [x] 6.1 Draft a request to `storytold/craft-libs` in the wiki's `bugs/storytold/` directory. Ask for a self-contained `harfbuzz-subset-sys`, and point to the version in `storytold/font-preview-service`. Present it as a packaging request, because upstream documents the current behavior. Verify that its links and quoted lines match upstream, and give it to the operator to file.

## Workflow follow-up

- At archive, sync the deltas into the living `cargo-git-vendor` and `storytold-craft-apps` specs and create `craft-language-data`.
- Mark section 2 of the wiki handoff `package-failure-native-gate-2026-12-06-handoff.md` as resolved, and the craft rows of section 4.3 in `package-failure-prefix-smoke-handoff.md`.
