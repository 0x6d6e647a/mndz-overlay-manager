# Tasks

Never change files or permissions in the real overlay. Tests build their own overlay and use a fake Docker and no network. Do not build or run tests while another session or an `update` is running.

## 1. Before the work

- [x] 1.1 Confirm that no other session and no `update` is building in `dist/`. Verify that `git status --short` shows nothing but this change's folder, and that `git diff 6b85ea2 -- src app test` is empty. If something has changed, check the design against it first.

## 2. Versions in the record (D3)

- [x] 2.1 Let the function that is now `capOverlayAtoms` take the newest overlay version with a KEYWORDS token for the host, in both directions, and rename it to match.
  - Verify with tests in `test/Test/Ensure.hs` for the scenarios "Recorded overlay atom behind the overlay is raised" and "Newest version is not for this host", including the second ensure that does not build, and with the same cases for `qlot` and for a `node-gyp` whose overlay version has only a newer revision.
  - Verify that a tool without any version for the host keeps its recorded version, and that the first two tests fail without the change.
  - The test "recorded bun-bin above the overlay is capped on rebuild" passes unchanged.

## 3. Waiting for the tools of the recorded image (D1)

- [x] 3.1 Move the condition for reuse out of `ensureDefaultTag` into one function, and add `imageWouldBuild`. Verify with a test in `test/Test/Ensure.hs` that `imageWouldBuild` and a following ensure agree in each of these cases: reusable, image gone, other image id, a need above the record, another generator, a newer base, and a failed registry request. Verify that the failed request is reported once, and that an image set with `MNDZ_MATERIALIZE_IMAGE` gives "no rebuild".
- [x] 3.2 Build `gateEnsure` from `imageTools` as D1 describes, with the new field `usdImageWouldBuild`, and set it in `app/Main.hs`.
  - Verify with tests in `test/Test/Waves.hs` for every scenario of "Tools that only the recorded image lists" and for "A needed tool is updated as well". Cover `bun-bin`, `qlot` and `node-gyp` as the tool that only the record lists.
  - Verify that `usdImageWouldBuild` is not called when no recorded tool has work, or when a needed tool has work.
  - Verify that the tests for a rebuild fail with the old `gateEnsure`.
- [x] 3.3 Add one test that uses the real image step, the real overlay lock and a fake Docker. The fake copies the overlay when a build starts and fails when an ebuild that it would install has no `Manifest` entry. Verify that a run with `bun-bin` and Autolith succeeds and that the image has the new `bun-bin`. Verify that the test fails with the old `gateEnsure` when the build is made to start between the rename and the `Manifest`.
- [x] 3.4 Cover the combinations that could block each other: `node-gyp` builds its own archive successfully while a recorded `bun-bin` is updated, the same with one job, and a full disk while the image waits for a recorded tool. Verify that each run ends within the time limit of the existing tests with the expected result for every package, and that the disk stall names the tool and not the packages that wait for the image.
- [x] 3.5 Update the paragraphs of `README.md` on image tools and on when a tool has settled: the image also waits for tools that only the old image has, but only when a rebuild is expected, and a rebuild takes and records their newest version for the host. Verify them against the delta of `ensure-materialize-image`.

## 4. The image exists before the first change (D2)

- [x] 4.1 Split the check for an existing image out of `ensureToolsImage`. Verify with tests in `test/Test/Ensure.hs`: image present, image gone, no record, and an image set with `MNDZ_MATERIALIZE_IMAGE`. The existing tests of `ensureToolsImage` pass unchanged.
- [x] 4.2 Add the step at the start of `mutateSigned`, with its fields in `UpdateSpineDeps` and in `app/Main.hs`, and stop the run when it fails.
  - Verify with tests in `test/Test/Waves.hs` for every scenario of the `portage-tools-container` delta, with a run that has only GitMv work and one that needs the final image. Verify that the test "Deleted image and an updated image tool" fails without the step.
  - Verify after a failed build that no package started, that nothing was committed or published, that there is exactly one failure, and that the image counter of the metrics is `failed` when units needed the final image.
  - Verify that `rebuild` stops in the same way.
  - Verify that the image row is shown while the missing image is built, and that no panel opens for this step when the image exists.
- [x] 4.3 Describe in `README.md` that a missing image is built again before the first change, that this can mean two builds, and that the run stops without changes when the build fails. Verify the text against the delta of `portage-tools-container` and the error text of 4.2.

## 5. Quality gate

- [x] 5.1 Run `openspec validate wait-for-image-tool-updates` and `just check`. Verify that the change is valid, with no warning except the two about the length of requirements that were already that long. Verify that `just check` passes without a lowered coverage floor and without a new exception for stan, weeder, coverage or compiler warnings.

## Workflow follow-up

- Archive the change and merge its spec deltas.
- In the next real `update` that rebuilds the image, check that `image.json` names the versions of `bun-bin`, `qlot` and `node-gyp` in the overlay.
- After that come the gate check for functions that only tests reach, then the rename of `Update.Go.Plan` and `Update.Go.Lanes`.
