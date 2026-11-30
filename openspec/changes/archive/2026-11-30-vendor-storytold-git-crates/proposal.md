# Proposal: vendor Storytold craft git crates through per-revision source replacement

## Why

`GIT_CRATES` holds one checkout per crate name, so pdfcraft 0.22.0, deckcraft 0.19.1, and effectcraft 0.25.1 cannot be updated: their locks pin craft-libs crates at several revisions, and `update` rejects them. The same layout also points every git pin at a path under `${WORKDIR}`, which Cargo hashes into `-C metadata`, so git-pinned crates miss the smoke sccache on every bump. A real-package spike on 2026-11-29 showed that per-revision `[source]` replacement onto vendored directory sources fixes both problems. With it, deckcraft 0.19.1 builds, a cadcraft bump drops from 33 Rust misses to 15 (wall −9%, CPU −7%), and downloads shrink for every app measured.

## What Changes

- Full-path materialize of a Storytold craft app vendors every git package in its `Cargo.lock` into the crates tarball, one directory per locked `(url, rev)` under `cargo_home/git/<repo>-<commit8>/`. Each revision goes through its own throwaway `cargo vendor`, which resolves inherited workspace fields and in-repo path dependencies. Packages under `[[patch.unused]]` are vendored too.
- The tarball carries `cargo_home/git/sources.toml`, one `[source]` replacement pair per locked revision. `Cargo.toml` and `Cargo.lock` stay exactly as upstream ships them.
- After packing, an offline `cargo metadata --locked` against the generated sources checks the vendored set inside the materialize container, before Manifest or smoke.
- The Cargo rewrite writes craft ebuilds with no `GIT_CRATES` block and no `SRC_URI+=" ${CARGO_CRATE_URIS}"` line. Their `src_prepare` calls a new `mndz-cargo_git_sources` after `default`. That function appends the fragment to Cargo's config and dies on a missing fragment or directory.
- Reusing a published crates release requires the vendored layout. An older release without it takes the full path. Committed ebuilds keep `GIT_CRATES` and `mndz-cargo_rewrite_patch_git_pins` until their next full-path bump.
- **BREAKING (operator-visible):** the multi-revision conflict guard and the pdfcraft `winprint` exception no longer apply to Storytold craft apps. pdfcraft, deckcraft, and effectcraft become updatable, so the documented `--exclude 'pdfcraft deckcraft effectcraft'` advice goes away. The guard stays for packages still on `GIT_CRATES` (`dev-util/codex`, `dev-util/cargo-llvm-cov`).

## Non-goals

- `dev-util/codex` and `dev-util/cargo-llvm-cov` keep `GIT_CRATES`. codex's Windows-only and wasm-only omission rule conflicts with a directory source, which must hold every locked git package.
- No forced repack or revbump of the current craft versions. Each app moves at its next full-path bump.
- No change to pycargoebuild upstream, and no new CLI flag or config key.
- No sccache hit-rate threshold as acceptance. Bumps that upgrade registry crates or move craft-libs to a new revision still miss, and no source layout can hide that.
- Removing `mndz-cargo_rewrite_patch_git_pins` from the eclass. That waits until no committed ebuild calls it.

## Capabilities

### New Capabilities

- `cargo-git-vendor`: vendoring Cargo git dependencies into a crates tarball as per-revision directory sources. Covers the throwaway vendor run, unused patch targets, the source fragment, the pre-publish offline resolve check, the vendored-layout reuse rule, and the ebuild shape that consumes it.

### Modified Capabilities

- `cargo-crates-assets`: crates tarball pack includes vendored git directories for Storytold craft apps. The `SRC_URI` rules no longer keep `CARGO_CRATE_URIS` for them. The patch-pin hook becomes the git-sources hook for new ebuilds. The lock and literal conflict guards exclude Storytold craft apps. The pdfcraft `winprint` exception is removed. The conflict report no longer points craft apps at the bug pack.
- `storytold-craft-apps`: git crates come from the crates tarball through `mndz-cargo_git_sources`. EffectCraft's Linux and target-only git crates are vendored, not listed in `GIT_CRATES`. The `src_prepare` patch-pin rewrite requirements apply only to ebuilds that still declare `GIT_CRATES`.

## Impact

- Manager code:
  - `src/Update/Cargo/Crates.hs`: materialize, pack, and the new vendor step.
  - `src/Update/EbuildEdit.hs`: the hook, `GIT_CRATES` and `CARGO_CRATE_URIS` stripping, and `ensureGitCrateSrcUri` scoping.
  - `src/Update/Cargo/Lock.hs` and `src/Update/Spine.hs`: conflict guard scoping and removal of the `winprint` exception.
  - The reuse adequacy path in `src/Update/Apply/Materialize.hs`.
  - Tests in `test/Test/EbuildEdit.hs` and the Cargo pack and lock tests.
- Overlay: `eclass/mndz-cargo.eclass` in the mndz-overlay repository gains `mndz-cargo_git_sources` and documentation of the departure from `GIT_CRATES`. The operator commits the overlay.
- Materialize container: runs `cargo vendor` with `RUSTC_BOOTSTRAP=1 -Zgit=shallow-deps` and `net.git-fetch-with-cli`, using the image's existing Rust and git; unused patch targets need online crates.io resolution. Crates tarballs for craft apps grow by 3 to 12 MB, and the GitHub archive distfiles they replace (26 to 145 MB per app) are no longer fetched.
- Docs: the README paragraph on multi-checkout `GIT_CRATES` failures and the `--exclude` advice (`project-docs`).
- Evidence: the wiki handoff `handoffs/cargo-git-vendor-source-replacement-handoff.typ` (spikes, decision record Q1–Q10, real-package measurement).
