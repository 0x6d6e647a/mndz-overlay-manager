# Design

## Context

See `proposal.md` for the motivation. This describes the code as of `44555fc`.

Every read of an ebuild goes through `src/Update/OverlayTree.hs`. Checks, planning and `gencache` use `withNewTreeLock`, which lets an `IOException` escape. Most of the apply phase uses `withOverlayTreeChecked`, which returns the error as text. Nothing between `withNewTreeLock` and `app/Main.hs` catches the exception, and packages run concurrently, so one bad file cancels all of them.

```
collectEbuilds --> select --> needsLiveGitHubApi --> plan or check --> dirty preflight --> image floors --> apply
  crash or           ^             crash                crash           stops all          stops all        text
  silent gap         names come from the ebuilds that were found
```

- `outdated` prints its results after all checks, so a crash hides every result.
- Git reports a file without read permission as modified. The dirty preflight therefore stops `update` for every package, even when only one package's plan failed.
- The dirty preflight checks `dev-lang/bun-bin` in every run, even when nothing uses it. It checks `dev-lisp/qlot` and `dev-build/node-gyp` only when a package of the run needs them, although a rebuilt image also installs the tools it had before.
- `collectEbuilds` uses `doesDirectoryExist`, which answers `False` for a broken link and for anything inside a directory that cannot be entered. That is the silent gap.
- The compile cache cleanup deletes the caches of packages that are not in the list of overlay packages.

Prototypes of D1 to D5 passed all 1853 unit and 543 integration tests in a separate worktree. `just check` was not run on them. The checks of D3 for image tools and Bun packages were tried later in another worktree. All 1853 unit tests passed, and one existing integration test needs a new setup, see task 3.3. D6, D7, broken links and the rule for categories were first built while this change was applied.

## Goals / Non-Goals

**Goals:**

- One place that decides whether an error is about reading the overlay.
- An unreadable package is never mistaken for an absent one.
- A small change: the case is rare.

**Non-Goals:**

- An `Either` in every signature that reads an ebuild.
- A new way to handle errors in the apply phase.
- The other places, about nine, that treat a missing category directory as "no versions" (for example in `src/Update/AtomClosure.hs`). After D5 no command gets that far with an unreadable category.

## Decisions

### D1: `withNewTreeLock` raises its own error type

```haskell
-- | A check or a plan could not read a file of the overlay. Names the path.
newtype UnreadableOverlay = UnreadableOverlay Text
instance Exception UnreadableOverlay

withNewTreeLock action = do
  lock <- newTreeLock
  withOverlayTreeChecked lock action >>= either (throwIO . UnreadableOverlay) pure

-- | Give this result when the action cannot read a file of the overlay.
orUnreadable :: (Text -> a) -> IO a -> IO a
```

Four places handle it:

| Place | Result |
|---|---|
| `trackedPlan` in `src/Update/Apply/Plan.hs` (`update` and `rebuild`) | `PlanHardFail` for the package |
| `checkOne` in `src/Update/Check.hs` | `FetchError` for the package |
| `needsLiveGitHubApi` in `src/Update/Check.hs`, for each package | "needs no request": the package fails in the next phase anyway |
| `gencachePackages` in `src/Update/Md5Cache.hs`, through `withOverlayTreeChecked` | `GencacheError`, which ends the command as other errors do |

A full disk, a network error and Ctrl-C have other types, so they still end the command.

`assessOverlayContent` reads the `Manifest` with `readEbuild` instead of `TIO.readFile`. That makes it strict UTF-8 in every locale and covers it with the same error.

`main` sets the locale encoding of the program to UTF-8. Reading the `Manifest` strictly was not enough for the `C` locale: the package failed at its `metadata/md5-cache` entry, whose description contains a dash outside ASCII, and `--refresh` ended with an uncaught exception because the output of a `git` or `gpg` command of the tree sync contains such a letter. Many other places read files and command output by the locale. One line covers them all, and changes nothing in a UTF-8 locale. It is only visible in a run of the program, so 6.2 checks it.

The fingerprint of the check cache in `src/Update/CheckCache.hs` reads the same files, so it reads them strictly as well. Otherwise a cached result could hide a file that the check cannot read. `gencachePackages` reads every ebuild of a selected package before it decides anything, live ebuilds included, because the inspection of the cache does not read an ebuild without a cache entry.

Alternatives:

- **Catch every `IOException` per package.** Smaller, but a full disk would then be reported as the fault of whichever package hit it.
- **Return an `Either` from every read.** The same behavior with about 30 changed places.

### D2: The error text

`ebuildExceptionMessage` puts the path in front of a text that already starts with it. A helper removes the second one. `applyOverlayFromPlan` in `src/Update/Apply.hs` reports a package's plan failure and then the failure of its closure session. The second is left out when the package has already failed.

### D3: What the dirty preflight checks

`runAfterPlan` in `src/Update/Spine.hs` checks in two places, both before any change to the overlay:

| When | Packages |
|---|---|
| Right after planning | each selected package whose plan did not end in `PlanHardFail`, and `dev-lang/bun-bin` when a selected Bun package needs work |
| After the image floors are known | the overlay packages that the image would install |

**Failed plans.** A package that failed is not touched later, so its uncommitted changes cannot be mixed into a commit. The list of selected packages is then unused. Its argument goes from `runAfterPlan` and `runPhases`, and `rebuildEntries` goes from `src/Update/Apply/Rebuild.hs`. When a plan fails because of a download, uncommitted changes of that package are not reported in that run. The next run reports them.

**Bun packages.** Their plans read the versions and `KEYWORDS` of `bun-bin` from the work tree. The check before each commit rejects a version that is not committed, but it does not compare `KEYWORDS`. The provider comes from `overlayCeilingProviderForKey`, applied to each `PlanNeedsWork`. The rule also holds when the plan of `bun-bin` itself failed, for example because of a download, since the Bun packages are then still planned from the files on disk. An ebuild of `bun-bin` that cannot be read fails the plans of the Bun packages, so it does not stop the run here.

**Image tools.** A rebuilt image installs the tools this run needs and every tool of the recorded image, because ensure builds the union of both. The check uses the same union:

```haskell
-- | Overlay packages that an image with these toolchains installs.
imageOverlayTools :: NeededFloors -> [PackageKey]          -- src/Update/Materialize/Floors.hs

-- | Toolchains of the recorded image, which a rebuild installs again.
recordedToolchains :: EnsureConfig -> IO NeededFloors      -- src/Update/Materialize/Ensure.hs

usdRecordedToolchains :: IO NeededFloors                   -- new field of UpdateSpineDeps
```

One check of `imageOverlayTools (unionFloors recorded t0Floors)` replaces the separate ones for `qlot` and `node-gyp`. The record is read only when `t0FullKeys` is not empty. If it is missing or damaged, there are no earlier tools, for the check and for the build alike. The same goes for an image set with `MNDZ_MATERIALIZE_IMAGE`, which is never rebuilt.

This matches `update-command` as it stands, which names the packages that the recipe will emerge.

Alternatives:

- **Skip only packages that failed on an unreadable file.** The plan result would have to carry the kind of failure, and an ebuild with wrong syntax would still stop everyone.
- **Check only the tools that this run's packages need**, as `qlot` and `node-gyp` are checked today. In a trial, an uncommitted `node-gyp` did not stop an update of `autolith` that went on to the image step. The edited tool would stay in the image until the next rebuild, because only versions are compared.
- **Check all three tools whenever an image is needed.** About 25 lines less, but it stops for tools that the image does not contain, and the specs and the README would need a different rule.
- **Check right before the image is built.** `bun-bin`'s own update is not committed at that point, and other packages may already be.

### D4: Image floors are read only for an image

`runAfterPlan` reads the versions of `bun-bin`, `qlot` and `node-gyp` in every run. It now does so only when `t0FullKeys` is not empty. That set already includes the packages that wait for `bun-bin`. With an empty set the three floors are `Nothing`, as for a tool that is not needed.

### D5: Discovery reports what it cannot read

```haskell
data UnreadablePackage = UnreadablePackage {upCategory, upPackage, upReason :: Text}

collectOverlay :: FilePath -> IO (Either DiscoveryError ([Ebuild], [UnreadablePackage]))
```

It replaces `collectEbuilds`. Tests that want only the ebuilds get a helper in `test/Test/Support.hs`, so no function stays in `src/` for tests alone.

One function examines a path, for the root, a category and a package alike:

| What it finds | Root or category | Package |
|---|---|---|
| Nothing there any more, not even a link | ignored | ignored |
| Something other than a directory | ignored | ignored |
| A link whose target cannot be examined | error | unreadable |
| A directory that cannot be listed or entered | error | unreadable |
| A readable directory | read | read |

- **Entering** is checked with `getPermissions`, because a directory with mode `644` can be listed, and its contents would look absent.
- **Skipped names:** those that start with a dot, because editors create broken links as lock files. At the top level also `eclass`, `licenses`, `metadata` and `profiles`.
- **Categories:** an unreadable child counts as evidence that its parent is a category.
- **Empty overlay:** the "no ebuilds found" error needs both lists to be empty.

The function is `directoryEntries` in `src/Overlay/Directory.hs`. It returns `Nothing` for the "ignored" rows and raises an `IOError` that names the path for the error rows. Later reads of a package directory use the same function through `listPackageDirectory` in `src/Update/OverlayTree.hs`: the versions of an overlay package for the architecture check, `bun-bin`, `qlot` and `node-gyp` for the ceilings and floors, and the scan for packages that pin another one. Each of them took a broken link for an absent package before. In a trial with the old scan, `update` renamed `bun-bin` away from the version that an unreadable `opencode` pins.

The error for a category is a new `DiscoveryError`, so all six commands get the clean ending they already have for a malformed file name.

Alternative for a category: **take the package names from Git's `HEAD` and go on.** This was built. `outdated` then proposed `dev-util/claude-code-bin 2.1.358 -> 2.1.358-r1 (refuses verify-sig on amd64, arm64)`, because the packages of `sec-keys` looked absent.

### D6: Unreadable packages keep their name

`loadValidatedEbuildsFull` in `app/Main.hs` returns them beside the ebuilds.

| Use | Change |
|---|---|
| Targets and `--exclude` | `resolveTargets` and `selectExcluding` take package keys instead of `PackageEntry` values, and get both kinds |
| `outdated` | one report with `FetchError` for each selected one |
| `update`, `rebuild` | a new field `usdUnreadable` of `UpdateSpineDeps`, added to the plan results as `PlanHardFail` |
| `gencache`, `smoke` | stop after the selection |
| `list` | see D7 |
| Compile cache (`sccOverlayNames`) | all names, selected or not, from `packageNames` beside `collectOverlay` |
| `packages.selected` in the metrics | counts them |

### D7: Exit statuses of `outdated` and `list`

`UpdateReport` gets a field for a check that failed only in part, such as "cannot tell which old versions are needed" beside a version line. Today that text sits among the warnings, together with notes that are not failures.

```haskell
reportPartialFailure :: Maybe Text             -- the new field

-- | Why the check failed, in whole or in part.
reportFailure :: UpdateReport -> Maybe Text
```

- `reportWithLeftovers`, `reportFromChannelCheck` and `applyRemovalOutcome` write the new field.
- `reportOutdated` in `src/CLI/Results.hs` logs failures as errors, as `update` does, and returns the reason. Its text comes from `runFailureReason` in `src/Update/Types.hs`, which `failureReason` uses too, so `run_end` says "2 packages failed: …" for both commands. When GitHub refused the run, that error comes first, and packages that failed only because of it are not counted.
- `packages.failed` and the package's progress row use `reportFailure` as well.
- `list` prints the atoms and logs the errors in a new function in `src/CLI/Results.hs`, which returns the reason. `app/Main.hs` is not covered by tests.

A refuse line for an unselected `bun-bin` is an answer, not a failure, and keeps exit `0`, as `outdated-command` already says.

Alternative: **exit `1` only for problems in the overlay.** Upstream outages would keep exit `0`, but packages with dependency assets do not distinguish the two causes yet. 52 of the 97 recorded `outdated` runs had a failed package, all of them from two upstream problems, and in each of those runs the result was incomplete.

### D8: Tests

- A file with the byte `0xFF`, a broken link and a link loop work for every user. Tests that remove permissions do not work as root, so each rule also has a test that does not depend on them, where one is possible.
- `planAndApply` in `test/Test/Support.hs` calls `planPackage` directly and would not see the handler in `trackedPlan`. The tests of `update` use `runUpdatePhases` with the real Git overlay of `withWorld` in `test/Test/LeftoverRuns.hs`.
- The limits in `.config/coverage.floors` stay as they are.

## Risks / Trade-offs

- [`outdated` exits `1` during an outage or for a package that stays broken upstream] → Chosen deliberately. The results are printed all the same, and the README says so. A search of the earlier sessions found one script that used the status, and it would have behaved the same.
- [A broken link at the top of the overlay stops every command, even when it is not a category] → The error names it. The overlay has no such link today.
- [A damaged ebuild usually shows up as an md5-cache mismatch, not as a syntax error] → Both fail the package with exit `1`, and the message names the `gencache` command.
- [An unreadable ebuild that is already committed fails every package that wants to commit] → Unchanged and intended: `overlay-atom-closure` checks all committed ebuilds before each commit and fails the unit when it cannot read one. The error names the path and says "already present in HEAD". The rules of D1 and D3 cover uncommitted damage and missing permissions, which Git's `HEAD` does not contain.
- [Uncommitted changes in a tool of the image stop `update` even when the image is reused] → Accepted. The stop comes before any change, and the message names the directory. Whether a rebuild follows cannot be predicted reliably, for example when the same run updates `node-gyp`.
- [An uncommitted edit of `bun-bin` stops every package of a run in which a Bun package needs work] → Chosen deliberately, as today.
- [An unreadable package also fails `dev-lang/bun-bin`'s own update when old versions of it are to be removed] → Intended: any package may pin one of them, as `leftover-versions` requires.
