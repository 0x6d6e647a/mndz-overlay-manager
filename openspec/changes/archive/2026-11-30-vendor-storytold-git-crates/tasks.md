# Tasks

## 1. Overlay eclass

- [x] 1.1 Add `mndz-cargo_git_sources` to `/home/mndz/repos/com.github/0x6d6e647a/mndz-overlay/eclass/mndz-cargo.eclass`, inside the include guard (design D4). It dies when `${ECARGO_HOME}/git/sources.toml` is missing or a named directory is absent, and appends the file to `${ECARGO_HOME}/config.toml` with `@ECARGO_HOME@` replaced. Keep `mndz-cargo_rewrite_patch_git_pins` unchanged, and keep the eclass free of `EXPORT_FUNCTIONS`. Verify with `bash -n` on the eclass and `pkgcheck scan --checks EclassCheck` (or `eclass` QA in `pkgcheck`) on the overlay. Do not commit the overlay.
- [x] 1.2 Update the eclass `@BLURB`, `@DESCRIPTION`, and a new `@FUNCTION` doc block. Say that craft apps take git crates from the crates tarball through `[source]` replacement instead of cargo.eclass's `GIT_CRATES`, and that the old function remains for unmigrated ebuilds. Verify the doc blocks render with `eclass-to-manpage` (or that `pkgcheck` reports no eclass doc errors).

## 2. Ebuild rewrite for craft apps

- [x] 2.1 In `src/Update/EbuildEdit.hs`, rename `storytoldPatchPinPackageNames` to name its role (Storytold craft apps), remove the `GIT_CRATES` block and the `SRC_URI+=" ${CARGO_CRATE_URIS}"` line for those packages, and make `ensureGitCrateSrcUri` skip them (design D6). Keep the generated crate-license block. Add tests to `test/Test/EbuildEdit.hs` for the `cargo-git-vendor` "Craft ebuilds carry no GIT_CRATES" and `cargo-crates-assets` "Storytold craft app drops the git fetch line" scenarios, and check that codex and cargo-llvm-cov still keep `GIT_CRATES` and the fetch line. Verify with `just coverage EbuildEdit`.
- [x] 2.2 Change the hook logic (`ensureStorytoldPatchPinHook` and helpers) so it replaces a `mndz-cargo_rewrite_patch_git_pins` call with `mndz-cargo_git_sources`, or inserts the new call after `default`. Keep the inherit insertion and the missing-`default` hard-fail. Cover the scenarios "Old hook is replaced", "Missing phase gains the hook", "Codex stays on its own layout", "Donor prepare body survives", and "Missing default hard-fails" from `cargo-git-vendor`. Update or remove the tests for the removed patch-pin hook requirements. Verify with `just coverage EbuildEdit`.
- [x] 2.3 Run the rewrite on the committed cadcraft 0.20.1 and pdfcraft 0.21.1 ebuilds as fixtures, the latter taken from the wiki `bugs/storytold/evidence/pdfcraft-0.21.1.committed.ebuild`. Check that the donor body survives (`IUSE`, `src_compile`, `src_test`, `src_install`, `CRAFT_FONTS_DIR`) and that only the git block, the fetch line, and the hook call change. Verify with a golden test in `test/Test/EbuildEdit.hs` passing under `just coverage EbuildEdit`.

## 3. Git vendor step

- [x] 3.1 Add an internal module, for example `src/Update/Cargo/GitVendor.hs` listed in `other-modules`. It groups lock git packages by `(url, kind, ref, commit)` and adds `[[patch.unused]]` git entries to their groups. It derives `<repo>-<commit8>` directory names and renders `sources.toml` deterministically in sorted source order (`cargo-git-vendor` "Git source fragment"). Reuse `Update.Cargo.Lock` parsing. Add unit tests that use the pdfcraft 0.22.0 lock (copied into `test/fixtures/` from the wiki evidence) for 18 sources, a branch-reference case, and a lock with no git packages. Verify with `just coverage GitVendor`.
- [x] 3.2 Generate each throwaway project (design D1):
  - dependencies use `default-features = false` and exact versions;
  - the root `[patch.*]` tables are copied through `toml-parser`, with relative `path` values made absolute against the lock root;
  - the real lock is copied in.

  Run `cargo vendor --respect-source-config` through the unit's `CommandRunner`, setting `RUSTC_BOOTSTRAP=1`, `-Zgit=shallow-deps`, and a Cargo home with crates-io replaced by the staged directory and `git-fetch-with-cli = true` on that command only (D2). Prune to the source's own packages, copy them into `cargo_home/git/<repo>-<commit8>/`, and delete that run's vendor output. Add the unused-target fallback from D3: rerun with the locked packages only, then an online throwaway without a lock or source replacement. Unit-test the generated manifests, the absolute-path rewrite, and pruning with a fake runner. Verify with `just coverage GitVendor`.
- [x] 3.3 Wire the vendor step into full-path Cargo materialize in `src/Update/Cargo/Crates.hs` for Storytold craft apps, after registry staging and before the archive is written. Pack `cargo_home/git/` with the existing tar/xz rules, so the `cargo-crates-assets` pack scenarios "Storytold craft tarball carries git sources" and "Non-craft tarball has no git sources" hold. Then add the offline resolve check from D5. In the materialize container, confirm that `cargo metadata --offline --locked` fails on a designcraft 0.21.1 tarball missing `egui_demo_lib`. If it passes, use the `cargo tree` fallback and record the choice in design.md. Verify with Crates tests in `just coverage Cargo` and a manual container check whose command and output go in this task's notes.
  - Notes (2026-11-29): a scratch driver ran the production `buildCargoCratesTarball` with `mkCargoOps` for `app-office/designcraft` 0.21.1 inside a container from `mndz-overlay-manager/materialize:local` (cargo 1.99.1). It used the session's user, `HOME=/home/builder`, the read-only Gentoo tree, and same-path `work/` and `out/` binds. Nothing was published. The steps ran clone, pycargoebuild, staging of 710 crates, vendoring, crates pack, and `cargo metadata`, in 3 min 21 s of wall time. Seven sources were vendored in nine `cargo vendor` runs: the egui source took the D3 fallback (all, then locked only, then online for unused targets). Its directory `egui-6d518fc7/` holds 14 packages, including `egui_demo_lib`, `egui_inspection` and `egui_system_font_provider`. The tarball is 61.1 MB, and no `git-vendor.log` was left.
  - Offline check: with `cargo_home/git/egui-6d518fc7/egui_demo_lib` moved out of the stage, `cargo metadata --format-version 1 --offline --locked` failed: ``error: patch location `https://github.com/storytold/egui.git?rev=6d518fc799681571963842f95b55a6b68431b15a` does not contain packages matching `egui_demo_lib` ``. After it was restored the check passed, and `Cargo.lock` and `Cargo.toml` stayed unchanged. `cargo metadata` performs the patch-location check, so the `cargo tree` fallback is not needed.
- [x] 3.4 Implement the failure reporting from D9: the `cargo git vendor failed:` messages, `git-vendor.log` in the unit directory, no log on success, and detection of the duplicate case naming both sources. Add tests for "Revision cannot be fetched", "Duplicate inside one revision's closure", and the offline-check failure ("Missing unused patch target is caught at pack") using fake runner output. Verify with `just coverage GitVendor`.
- [x] 3.5 Raise the full-path disk estimate for Storytold craft apps in `src/Update/DiskSpace.hs` by the transient vendor copy (design R1). Base the factor on the staged-crates size measured on a real craft unit during 3.3, and record that measurement in design.md, which closes its open question. Add a `test/Test/DiskSpace.hs` case showing a craft app's estimate exceeds a non-craft Cargo unit's for the same baseline. Verify with `just coverage DiskSpace`.

## 4. Conflict guards and docs

- [x] 4.1 Exempt Storytold craft apps from `gitLockConflict` in `src/Update/Spine.hs` and from `gitCratesConflict` in `src/Update/Cargo/Crates.hs`. Delete the pdfcraft `winprint` exception in `src/Update/Cargo/Lock.hs` and its tests (design D7). Add tests for "Multi-revision craft releases proceed", "A non-craft lock conflict still fails", and "Craft app donor with duplicate winprint rows", and keep the codex filter test. Verify with `just coverage Lock` and `just coverage Spine`.
- [x] 4.2 Rewrite the README paragraph on multi-checkout `GIT_CRATES` failures (around line 256), per `project-docs`:
  - the rejection applies only to packages still on `GIT_CRATES`;
  - Storytold craft apps vendor git crates into their crates tarball;
  - drop the `--exclude 'pdfcraft deckcraft effectcraft'` advice;
  - document the new pack failure messages and `git-vendor.log`.

  Verify by reading the section against the `cargo-git-vendor` and `cargo-crates-assets` deltas. `just check` covers the markdown lint.

## 5. Reuse layout check

- [x] 5.1 On the reuse path in `src/Update/Apply/Materialize.hs`, after a craft app's crates tarball is downloaded and verified, list its members with host `tar -tJf`. If the PV's lock records git packages and `cargo_home/git/sources.toml` is absent, hard-fail before mutation and name the release as predating vendored git sources (design D8). Add tests for "Release packed before vendoring" and "Vendored release is reused" using small fixture tarballs. Verify with `just coverage Materialize`.

## 6. Integration

- [x] 6.1 With the operator's go-ahead, since it publishes assets and commits to the overlay, run `just run update deckcraft`. Confirm the unit vendors 10 git sources, passes the offline check and the smoke gate, and publishes. Read the published tarball and check that it contains `cargo_home/git/sources.toml` and both `craft-codepage` revisions. Record the result in this task's notes.
  - Notes (2026-11-30): the operator ran the update, which bumped deckcraft from 0.18.1 to 0.20.0. It passed the offline check and the smoke gate, then published: overlay commits `5a20e58` (bump) and `b6404bc` (prune), assets commit `2d3238d`, release `deckcraft-0.20.0`. The eclass hook went out first, squashed into overlay `402ee9c`.
  - The new ebuild has no `GIT_CRATES` and no `${CARGO_CRATE_URIS}`, and its `src_prepare` calls `mndz-cargo_git_sources`.
  - The downloaded `deckcraft-0.20.0-crates.tar.xz` is 66,100,648 B and its SHA512 matches the Manifest. It contains `cargo_home/git/sources.toml`, which maps 4 revisions to directories: `craft-libs-8fa4db64` (46 packages, including `craft-codepage`), `egui-b9770908` (14), `vectorcraft-6b3a6b87` (2) and `winit-a517b384` (1).
  - That matches the v0.20.0 `Cargo.lock` exactly: 63 git packages across those 4 revisions.
  - The expected "10 sources, two `craft-codepage` revisions" came from an older deckcraft lock. Upstream 0.20.0 moved to a single `craft-libs` revision, so the multi-revision path was not exercised here. The pdfcraft 0.22.0 fixture and the GitVendor tests still cover it.
- [x] 6.2 Run `openspec validate vendor-storytold-git-crates` (only the two pre-existing long-text warnings may remain) and `just check`. Both must pass.

## Workflow follow-up

- The operator signs and commits the `mndz-cargo.eclass` change in mndz-overlay before the first craft app bump that uses the new hook.
- Archive the change with `/mndz-openspec-finish` once every task is done.
- After archive, update the memory notes `known-broken-packages` (pdfcraft, deckcraft, effectcraft no longer blocked) and `cargo-git-vendor-decisions` (shipped).
- After every committed craft ebuild has moved to `mndz-cargo_git_sources`, open a follow-up change. It removes `mndz-cargo_rewrite_patch_git_pins`, the patch-pin spec rules, and the "Patch-pin rules apply only to the old hook" requirement.
- Consider a later change for `dev-util/codex` and `dev-util/cargo-llvm-cov`, which needs its own decision on target-only git packages.
