# Proposal

## Why

`update` cannot ship `app-office/wordcraft` 0.20.x. It now depends on the git crate `harfbuzz-subset-sys`, whose build script compiles `../../src/harfbuzz-subset.cc` from the root of its repository. Upstream documents that the crate needs a checkout of the whole repository. The manager's git vendoring keeps only the package directory, so the file is missing and the compile fails.

Two further problems affect the same packages:

- wordcraft, pdfcraft and photocraft take their translations from `storytold/craft-i18n`, at the commit in each app's `craft-i18n.rev`. The overlay never supplies it, so all three build with an English-only interface. wordcraft also loses its embedded dictionaries and most hyphenation.
- The wordcraft, pdfcraft, deckcraft and designcraft ebuilds read `/usr/share/craft-fonts` without the Gentoo Prefix offset, so they fail the prefix gate. pdfcraft 0.23.2 is already held for this, and wordcraft 0.20.x would be next.

## What Changes

**Git vendoring**

- Vendor `harfbuzz-subset-sys` in its repository's layout, with the repository's `src/` and `COPYING`, so `../../src` resolves.
- Fail the unit during vendoring when any other vendored build script names a path outside its package that the tarball does not contain.

**Language data**

- For every Storytold craft app whose tag has a `craft-i18n.rev`, pack that commit's catalogs for the app, the shared catalogs and the proofing data into the crates tarball.
- Offer the app's languages as `l10n_*` USE flags, all enabled by default. A user's `L10N` setting selects which languages are compiled in.
- Have the manager write the language list and the eclass call into the ebuild.
- **BREAKING** (operator): reusing a pinned craft app's crates release that has no language data hard-fails, and asks for the release to be removed so the full path can republish it.

**Overlay**

- Add the language function and flags to `mndz-cargo.eclass`.
- Publish `-r1` revisions of wordcraft, pdfcraft, deckcraft and designcraft that use the prefixed font path. The wordcraft revision also corrects its `LICENSE`.
- Run `update` for wordcraft, pdfcraft and photocraft.

**Upstream**

- Draft a request to `storytold/craft-libs` for a self-contained `harfbuzz-subset-sys`. The operator decides whether to file it.

## Non-goals

- Keeping whole repository checkouts in the tarball, or working out extra files from build scripts automatically.
- Linking the system `media-libs/harfbuzz`.
- Detecting paths that a build script assembles at run time.
- Rebuilding crates tarballs for versions that are already published.
- Adding language data to craft apps without a `craft-i18n.rev`.
- A smoke check for translations or spelling.
- Fixing the other packages with unprefixed paths, such as autolith and cmake-language-server.

## Capabilities

### New Capabilities

- `craft-language-data`: supplies the pinned translations and proofing data to Storytold craft apps, and lets users select languages with `L10N`.

### Modified Capabilities

- `cargo-git-vendor`: a git package can be vendored with files from its repository, its source directory can be below the revision directory, and a build script path that the tarball lacks fails the unit.
- `storytold-craft-apps`: the shared font path includes the Gentoo Prefix offset.

## Impact

- **Manager:** `src/Update/Cargo/GitVendor.hs`, `src/Update/Cargo/Crates.hs`, the craft hook in `src/Update/EbuildEdit.hs`, the Cargo plan check in `src/Update/Spine.hs`, the reuse and write paths under `src/Update/Apply/`, their tests, and the craft app section of `README.md`.
- **Overlay (sibling `mndz-overlay` repository):** `eclass/mndz-cargo.eclass`, `licenses/SCOWL`, and the wordcraft, pdfcraft, deckcraft, designcraft and photocraft packages.
- **Assets:** crates tarballs grow by about 1 MB for HarfBuzz (wordcraft only) and by 2 to 3 MB for language data.
- **Users:** the three apps gain `l10n_*` flags. Changing `L10N` rebuilds them. The four `-r1` revisions cause one rebuild with no functional change outside Gentoo Prefix.
- **Network:** planning makes one more GitHub request per craft app version that needs work, and packing a pinned app fetches one more repository.
- **CLI and configuration:** unchanged.
