# Tasks

Overlay paths are in the sibling `mndz-overlay` repository, under `dev-util/autolith/`.

## 1. Preconditions

- [x] 1.1 Confirm that `smoke-language-flags-off` is finished in both repositories. Verify that `openspec list --json` no longer lists it, and that `git status --short` shows only this change in the manager and nothing in the overlay.

## 2. Overlay: donor revision

- [x] 2.1 `git mv autolith-0.78.0.ebuild autolith-0.78.0-r1.ebuild`. Replace the `payload` list with the removal-based selection (design D1). Verify on fresh unpacks of 0.71.1, 0.78.0 and 0.79.0 that `git write-tree` matches the old list for the first two, and the old list plus `lodes` for 0.79.0, with no untracked file left and nothing from `.qlot` committed.
- [x] 2.2 Mark loaded systems immutable at the end of `relocate-to-live-source-root` (design D2). Verify that `files/relocate-images.py --check` still accepts a fresh 0.79.0 tree and that the extracted heredoc loads in `sbcl --script`.
- [x] 2.3 Add the clean-tree check at the end of `src_compile` (design D3). Verify in a scratch Git tree that it passes when clean, and that an untracked file and a changed tracked file each stop it with a message naming the file.
- [x] 2.4 Add the upgrade message to `pkg_postinst` and inherit `optfeature` (design D5). Verify by calling the phase from a scratch harness that it prints for 0.78.0 → a share with `lodes/`, and stays silent for 0.79.0 → 0.79.1, a fresh install, and a share without `lodes/`. Check that the printed path includes `EPREFIX`.
- [x] 2.5 Update the license inventory comment for `daphne` and `sbcl-workers`. Verify that both ship the COLL text in the 0.79.0 dependency archive and that the `LICENSE` value is unchanged.
- [x] 2.6 Let the post-install probe run (design D8). Verify with the phase body that it stays silent for a healthy core, warns for a broken one, and does not run for another `ROOT`. Verify in the rehearsal container that an install from source and one from a binary package both print no warning, and that a broken core does.

## 3. Lode check

- [x] 3.1 Add the `lodes` mode to `files/installed-check` (design D4). Verify with a stubbed `autolith` that it fails when one status line reports an error and the command exits `0`, fails for 0.79.0 without packaged lodes, and passes for 0.71.1.
- [x] 3.2 Add the `lodes` check to `autolithDef` in `src/Smoke/Definitions.hs`. Extend `testAutolith` and `testAutolithEarlier` in `test/Test/SmokeDefinitions.hs`: stub the new command, raise the command count to 12, and assert that a failed lode run fails only `lodes`. Verify with `just coverage autolith`.
- [x] 3.3 Run `openspec validate fix-autolith-lode-packaging --strict` and `just check`. Verify that both pass.

## 4. Smoke and rehearse before committing

- [x] 4.1 Regenerate the package's md5-cache entries without staging or committing anything. Verify that `0.78.0-r1` replaces `0.78.0` and that the Manifest is unchanged.
- [x] 4.2 Run `just run smoke --type all autolith`. Verify that native and prefix pass every check, including `lodes`, for `0.71.1-r3` and `0.78.0-r1`. Record the run ID.
  - Result, 2026-12-24: all four runs passed all 12 checks. The types ran side by side as `smoke --type native` (run `20261224T130209-0800-1975287.7547`) and `smoke --no-compile-cache --type prefix` (run `20261224T131036-0800-1995741.2cb2`), because both types hold one compile-cache lock per package.
- [x] 4.3 Rehearse 0.79.0 natively by hand in the native smoke image (design D7), from an uncommitted copy of the donor and the two distfiles in the manager's cache. Verify that:
  - both distfiles match the `DIST` lines in the held `overlay.patch`
  - the build and staged validation pass
  - every installed check passes as an unprivileged user with the network detached
  - `lodes` reports all four packaged lodes and its own lode as active, after Portage has removed the build directory
  - Result, 2026-12-24: both distfiles matched, and all 12 checks passed. With other builds running on the same machine, `registry` took 314 s and `explicit-recovery` 386 s.
- [x] 4.4 Remove the rehearsal container and the temporary 0.79.0 files. Verify that the overlay's `git status` shows only the donor rename and edits, `files/installed-check` and the md5-cache.

## 5. Publish

- [x] 5.1 After the operator confirms, commit the donor as `dev-util/autolith: 0.78.0-r1`, signed, and push it. Verify the signature, the path list, and that the branch matches its upstream.
  - Committed 2026-12-24 as `34b476d` with a good signature, and pushed. The overlay's `master` matches its upstream.
- [x] 5.2 Run `just run outdated --refresh autolith`. Record the version it selects and the versions it would remove. If the version is newer than 0.79.0, compare its top-level files and dependency licenses with 0.79.0 first.
  - `outdated` selects 0.79.1 for every `~arch` lane and removes 0.78.0. `0.71.1-r3` stays. Compared with 0.79.0, its top-level files, lodes, image builders and `qlfile.lock` match 0.79.0, so the dependency licenses are the same, and `files/relocate-images.py --check` accepts it.
- [x] 5.3 After the operator confirms, run `just run update autolith`, or have the operator run it if signing needs their terminal. Verify that:
  - the generated ebuild has the donor's body
  - the native and prefix gates pass every check, including `lodes`
  - the assets release exists
  - the signed version and prune commits are pushed
  - no autolith unit is held
  - Result, 2026-12-24: the operator ran it as run `20261224T135927-0800-2065951.effd`, which published 0.79.1 and exited 0. The ebuild differs from the donor only in its `# Upstream commit:` line, which names the commit of the `v0.79.1` tag. All six gates (0.79.1 before publishing, then `0.71.1-r3` and 0.79.1 before the prune, each native and prefix) passed all 12 checks. For 0.79.1, `lodes` reported the four packaged lodes and its own lode as active in both types. The published archive matches the Manifest, and the run held nothing.
- [x] 5.4 Record the run IDs, versions and commits in this file, including how long `explicit-recovery` took. Verify that it stayed well under its 600 s limit; it was about 1.3 times slower than 0.78.0 in a scratch run on a busy machine.
  - Published 2026-12-24, all signed and pushed: assets `e6677a6` (release `autolith-0.79.1`), overlay `18bfcc2` (0.79.1) and overlay `b8c8732` (prune of `0.78.0-r1`). The overlay now holds `0.71.1-r3` and 0.79.1.
  - `explicit-recovery` on 0.79.1 took 134.5 s and 150.2 s native, and 127.9 s and 128.0 s prefix, so at most a quarter of its limit. `registry`, with the same limit, took at most 119.3 s.

## Workflow follow-up

- Archive with both deltas synced, for example with `/mndz-openspec-finish fix-autolith-lode-packaging`.
- The held entry `20261223T191314-0800-3563889.812f/dev-util/autolith-0.79.0` is not resumed. Its patch has the old template.
