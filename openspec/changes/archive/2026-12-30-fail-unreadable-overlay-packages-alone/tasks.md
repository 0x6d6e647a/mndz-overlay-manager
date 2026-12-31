# Tasks

Never change permissions or files in the real overlay. Tests build their own, and real runs use a copy. No test uses the network. Tests that remove permissions restore them before the directory is deleted.

## 1. Before the work

- [x] 1.1 Confirm that no other session and no `update` is building in `dist/`. Verify that `git status --short` shows nothing but this change's folder, and that `git diff 44555fc -- src app test` is empty. If something has changed, check the design against it first.

## 2. Files that cannot be read (D1, D2)

- [x] 2.1 Add `UnreadableOverlay` and `orUnreadable` to `src/Update/OverlayTree.hs`, let `withNewTreeLock` raise it, and name the path once in the message. Verify with tests in `test/Test/OverlayTree.hs`: a file that is not UTF-8, a missing file and one without read permission give `UnreadableOverlay` with the path exactly once, while an `IOException` of another kind outside the read and an asynchronous exception pass `orUnreadable` unchanged.
- [x] 2.2 Handle it in `checkOne` and `needsLiveGitHubApi`. Verify with tests in `test/Test/CheckPlan.hs`, each with a second package that is still reported: an unreadable ebuild of an npm, a GitMv and a channel package, and a `dev-lang/bun-bin` ebuild that fails the Bun package and names that file. Verify that an I/O error raised by the fetcher still ends the check.
- [x] 2.3 Read the `Manifest` with `readEbuild` in `assessOverlayContent`. Verify with a test that a `Manifest` with the byte `0xFF` fails the package. The locale of a process is shared by all its tests, so the case with `é` in the `C` locale is checked in 6.2.
- [x] 2.4 Handle it in `trackedPlan`. Verify with a test of `runUpdatePhases` on the overlay of `withWorld`, with a committed ebuild whose permissions are removed, and with a test of `planRebuild`: the package fails, the others get their plans. Verify that both fail without the handler.
- [x] 2.5 Leave out the second error of a package that already failed, in `applyOverlayFromPlan`. Verify in the test of 2.4 that each package has exactly one failure among the outcomes.
- [x] 2.6 Use `withOverlayTreeChecked` in `gencachePackages`. Verify with a test in `test/Test/Md5Cache.hs` that an unreadable ebuild gives an error with the package and the path, that `egencache` does not run for it, and that nothing is committed.
- [x] 2.7 Document unreadable files in `README.md`: a paragraph with an example in the `outdated` section after "Gentoo ebuilds that cannot be read", and a sentence each under `update` and `gencache`. Verify the example against the output of a run on a copy.

## 3. From planning to applying (D3, D4)

- [x] 3.1 Take the packages for the dirty preflight from the plan results, and remove the arguments and `rebuildEntries` that become unused. Verify with a test in `test/Test/LeftoverRuns.hs` that an uncommitted, damaged ebuild of `opencode` fails alone and stays as it is, while `deno-bin` is committed. Verify that uncommitted changes of a package whose plan succeeded still stop the run, and that the first test fails without the change.
- [x] 3.2 Read the image floors only when `t0FullKeys` is not empty. Verify with tests that an unreadable `node-gyp` ebuild does not stop a run that needs no image, and that a run that needs one ends before any overlay change with an error that names the ebuild.
- [x] 3.3 Check `dev-lang/bun-bin` after planning only as D3 describes, and replace the later checks of `qlot` and `node-gyp` with one check of `imageOverlayTools`. Add `recordedToolchains` and `usdRecordedToolchains`.
  - Verify with tests in `test/Test/Waves.hs` that these stop before any image step: an uncommitted `node-gyp` or `bun-bin` with `autolith` and a record that lists the tool, an uncommitted `qlot` with `autolith` and no record, and an uncommitted `bun-bin` with a `ralph-tui` that needs no image. Verify that the `node-gyp` and `ralph-tui` cases fail when the matching rule is taken out.
  - Verify that these go on: an uncommitted `node-gyp` or `bun-bin` with `autolith` and no record, and an uncommitted `bun-bin` with `grok-build-bin`, which is committed.
  - Verify in `test/Test/LeftoverRuns.hs` that an unreadable, uncommitted `bun-bin` ebuild fails `bun-bin` and `opencode`, while `deno-bin` is committed.
  - Verify in `test/Test/Ensure.hs` that `recordedToolchains` returns the recorded tools, and none for a missing record, a damaged record and an image set with `MNDZ_MATERIALIZE_IMAGE`.
  - The existing test "leftover bun-bin dirt fails update dolt without ensure" expects the stop although its `dolt` plan fails. Give it a run that needs the image and a record that lists `bun-bin`, and keep its assertions.
- [x] 3.4 Update the paragraph on the plan phase and the text on the third stop press in `README.md`. Verify them against the deltas of `update-command` and `held-units` and the third requirement of the `project-docs` delta.

## 4. Directories that cannot be read (D5, D6)

- [x] 4.1 Replace `collectEbuilds` with `collectOverlay` in `src/Overlay/Discovery.hs`, and move the test calls to a helper in `test/Test/Support.hs`. Verify with a test in `test/Test/Overlay.hs` for every scenario of the `ebuild-discovery` delta, including a link loop, a category whose only package is unreadable, and a root directory that cannot be listed. The existing discovery tests pass with the same expectations.
- [x] 4.2 Let `resolveTargets` and `selectExcluding` take package keys. Verify with tests in `test/Test/Targets.hs` that an unreadable package can be named, given as a bare name and excluded, and that a bare name shared with a readable package is ambiguous. No other expectation of the target tests changes.
- [x] 4.3 Return the unreadable packages from `loadValidatedEbuildsFull`, pass them to `update` and `rebuild` as `usdUnreadable`, and to `outdated` as reports. Verify with a test in `test/Test/LeftoverRuns.hs` that `deno-bin` is committed while the `opencode` directory cannot be listed, that `opencode` has one failure that names the directory, and that an unselected one changes nothing.
- [x] 4.4 Stop `gencache` and `smoke` after the selection when a selected package is unreadable, and give the smoke environment the names of all packages, through the helper of D6. Verify with a test that passes the helper's names to the cleanup plan that the cache of an unreadable package stays and that of an absent package goes. The stop itself is checked in 6.2.
- [x] 4.5 Extend the README paragraph of 2.7 to package and category directories, with what `list`, `gencache` and `smoke` do. Verify against the first requirement of the `project-docs` delta.

## 5. Exit statuses of `outdated` and `list` (D7)

- [x] 5.1 Add the field for a partial failure and `reportFailure` to `src/Update/Types.hs`, and write it in the three functions of D7. Verify with tests for a GitMv, a channel and a `DepsAndAssets` package that has a version line and unknown removals: the line is printed, and `reportFailure` gives the reason. Verify that "ahead" and "waiting for an architecture" give none.
- [x] 5.2 Log failures as errors in `reportOutdated` and return the reason, sharing the wording with `failureReason`. Verify with tests: no failure, one failed download beside an outdated package, a partial failure, warnings only, a refuse line only, and a GitHub refusal together with an unrelated failure. Check the exit reason, the log level and the printed lines in each. Go through the existing tests of `reportOutdated` and change only expectations that the `outdated-command` delta changes.
- [x] 5.3 Use `reportFailure` for `packages.failed` and the progress row. Verify with a test that a partial failure ends its row as failed.
- [x] 5.4 Print the list through a new function in `src/CLI/Results.hs`. Verify with tests that it prints every atom, logs one error for each unreadable package and returns a reason, and that it returns none without unreadable packages.
- [x] 5.5 Update the `list` and `outdated` sections of `README.md`: which messages are warnings, which are errors, and the exit statuses. Correct the sentence after the example for a failing host, which says that the exit status does not change. Verify that no other sentence contradicts the new status with `grep -n 'exit' README.md`.

## 6. Quality gate and real runs

- [x] 6.1 Run `openspec validate fail-unreadable-overlay-packages-alone --strict` and `just check`. Verify that both pass, without a lowered coverage floor and without a new exception for stan, weeder, coverage or compiler warnings.
- [x] 6.2 Run the built binary with `--no-metrics` on a temporary copy of the overlay, one case after another: an ebuild without read permission, a package directory with mode `000`, with mode `644` and as a broken link, and `sec-keys` with mode `000` and `644`. Add a `DepsAndAssets` package whose `Manifest` contains `é`, checked with `LC_ALL=C outdated --refresh`. Run `list`, `outdated`, `gencache` for the affected package, and `smoke` for the affected package in the directory cases. Verify the message, the exit status and that the lines of the other packages are the same as with an intact copy. Verify that `git status --short` of the real overlay is the same as before.

## Workflow follow-up

- Archive the change and merge its spec deltas. Check that `openspec/specs/outdated-command/spec.md` no longer contains "Soft warnings on stderr".
- Next is a change of its own: the image step does not wait for a `bun-bin`, `qlot` or `node-gyp` update of the same run when only the recorded image contains that tool. `imageOverlayTools` gives the tools to wait for.
- After that come the gate check for functions that only tests reach, then the rename of `Update.Go.Plan` and `Update.Go.Lanes`.
