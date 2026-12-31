# Design

## Context

See `proposal.md` for the motivation. This describes the code as of `6b85ea2`.

`runAfterPlan` in `src/Update/Spine.hs` builds `gateEnsure`, the tools whose update the image step waits for. It contains a tool only when `t0Floors`, the needs of this run, contain it. `ensureDefaultTag` in `src/Update/Materialize/Ensure.hs` builds the union of the record and those needs.

```
start --> up-front image --> packages start -----------------------------> commits
          (new, D2)            |  tool update: rename, Manifest, smoke test
                               |  image step: waits for gateEnsure (D1), then builds
                               v
                      each Manifest step uses the tools container
```

- BuildKit copies the overlay once, about 2 seconds after the build starts. A test with a real build showed that a file renamed later is not seen. Only the start of a build has to be protected.
- In 11 recorded builds, 0.08 to 1.03 seconds passed between the image inspection and the start of the build.
- The tools container starts with the first Manifest step, through `ensureToolsImage`. When the recorded image is gone, that call builds the recorded tools, `bun-bin` included, after the ebuild was renamed.
- A failed start of the tools container is kept for the rest of the run, so every later Manifest step fails too.

Prototypes of D1 and D2 passed all 1868 unit and 564 integration tests together in a separate worktree, with a record that lists all three tools. In that prototype D2 ran only when an image tool had work. The prototype of D3 passed the same tests by itself. `just check` was not run on them. The stop of D2 and its use in every run have not been tried.

## Goals / Non-Goals

**Goals:**

- One rule for reuse, shared by the prediction and by ensure.
- No extra registry request in a run where no recorded tool has work.
- A small change that reuses `imageOverlayTools`, `recordedToolchains` and `observeImage`.

**Non-Goals:**

- A prediction that is always right. A wrong one gives the behaviour of `6b85ea2`.
- New states in the scheduler or in the disk admission. Both already work with any set of `gateEnsure`.

## Decisions

### D1: The image waits for recorded tools only when a rebuild is expected

`imageTools`, which the check for uncommitted changes uses today, is computed before `gateEnsure`:

```haskell
updated  = [k | k <- imageTools, hasWork k]            -- tools a rebuild would install
needed   = any (`elem` imageOverlayTools t0Floors) updated
gateEnsure
  | needed || rebuildExpected = updated
  | otherwise = []
```

`rebuildExpected` comes from a new `imageWouldBuild :: EnsureConfig -> NeededFloors -> IO Bool` in `Ensure.hs`, passed in as `usdImageWouldBuild`. It is asked only when `updated` is not empty and `needed` is false. The condition for reuse moves out of `ensureDefaultTag` into one function that both use: the image id matches the record, `floorsSatisfy`, the same generator, and no newer base.

- The prediction runs the base check without its warning, because ensure repeats the check and warns itself.
- When a needed tool has work, the image waits for all updated tools without asking. `node-gyp` needs this: its needs come from the ebuild on disk, not from the planned version. After a bump of only the revision the image could be reused, so this rule sometimes waits without need, as it does now.
- `bun-bin` commits only after the image step has ended, whether the image waited for it or not. Until now the image step made that commit first and then released the packages that wait for the image. The commit waits for `bun-bin`'s smoke test, so those packages waited for it too, even with a reused image. `runAdmitPool` in `src/Update/Apply.hs` therefore releases them first when the image did not wait for `bun-bin`. When it did wait, the order stays as it is.
- `imageOverlayTools` counts `qlot` when the image has SBCL or `qlot`. `gateEnsure` checked only SBCL. The needs of a run always contain both or neither, so nothing changes for them.

Alternatives:

- Always wait for `updated`. About 25 lines less, but in 4 of 5 recorded runs with work for a tool that only the record lists, the image was reused. In three of them the wait would have cost between about 5 and 14 minutes.
- Hold the overlay lock during the build. It would block all other packages for the whole build.

### D2: The image for the Portage tools exists before the first change

`mutateSigned` runs a new step first, after the password prompts and before any package starts. It runs when `maySign` holds, that is when the run will change the overlay.

- `Ensure.hs` gets a function that tells whether the image for the tools exists, split out of `ensureToolsImage`. With `MNDZ_MATERIALIZE_IMAGE` the answer is always yes. The check is one `docker image inspect`, a median of 24 ms in 98 recorded calls.
- When it is missing, `ensureToolsImage` builds it inside `withReadyStep` and `observeImage`, like the image step of a run without a tool to wait for. The existing image row therefore shows it. No panel opens when the image exists.
- When the build fails, the run returns one failure without a package, as a failed signing setup does. Its text starts with "could not build the image for the Portage tools:", followed by the reason. If units needed the final image, `recordEnsure` marks the image as failed in the metrics.
- `runRebuildPhases` uses the same path, so `rebuild` gets both.

The step builds only what the record lists. Alternatives:

- Build the needs of this run at the same time. It would usually save the second build, but a toolchain that cannot be built would then stop packages that do not need the final image.
- Only when an image tool has work. That is the case where the order of the steps breaks the build, but in other runs a failed build would still leave renamed ebuilds behind.
- Let each package fail, as now. Every update writes its `Manifest` in that container, so none could succeed.

### D3: The record names the installed version

`capOverlayAtoms` in `Floors.hs` lowers a recorded version that is above the overlay. It becomes a function that takes the newest overlay version with a KEYWORDS token for the host, in both directions, and is renamed to match. It gets the architecture as an argument, which its only caller has. `keywordsHasTildeOrBare` already decides whether a token fits.

- Taking the newest version of all fails. With `bun-bin` 1.5.0 only for arm64, the build on amd64 is refused with "no host-arch ebuild".
- The recipe then asks for the same version that the record names. Until now it asked for the old number, and Portage chose the newest version it could see.

## Risks / Trade-offs

- [The image or its base changes between the prediction and the image step] → The build does not wait for recorded tools, as at `6b85ea2`. The next run repairs a failed build. An image with a held version stays until the next rebuild, and is used only by packages that need that tool.
- [The missing image is also too old] → Two builds. The second reuses the base layers and locally built packages, so it should be shorter. This was not measured. In 97 recorded runs the image was missing once.
- [No record exists, but the build caches do] → The first build has no toolchains, and its `eclean-pkg --deep` removes the built packages of the toolchains from the cache. The second build has to fetch or compile them again. This happens only when `image.json` was deleted.
- [The image is missing at the start and the up-front step builds it again] → A rebuild was still expected, so the image step waits for the recorded tools although it can then reuse the image. The wait costs time but nothing else.
- [A short network fault stops the whole run] → Nothing has changed, so the run can be repeated at once.
- [Deadlock or false stall] → The image waits before it takes a slot, the three tools do not depend on each other, and the disk admission gets the same `gateEnsure`. The tests cover one job, a full disk, and all three tools together.
- [`node-gyp` builds its archive while a recorded `bun-bin` is updated] → The prototype covered only the case where the first image for `node-gyp` fails. Task 3.4 adds the other one.
