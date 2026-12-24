# Design

## Context

See proposal.md for the motivation. Facts that shape the approach:

- GHC reports a warning only while it compiles a module. A module that was built with a warning is saved, and later builds skip it.
- `scripts/with-flavor` owns the Cabal flags and gives each flavor its own directory. The gate's first compile step is `scripts/with-flavor release -- build all`, which covers the library, the executable and the tests.
- hk keys the build step on `.cabal`, `scripts/` and `.config/`, so changing the flags invalidates a stored pass.
- `base ^>=4.20.2.0` ties the package to one GHC release, so a compiler upgrade is always deliberate.

### Evidence

Behavior of strict flags, from scratch packages built with the project's GHC 9.10.3 and Cabal 3.16.1:

| Case | Result |
|------|--------|
| Lenient build with a warning, then `-Werror` in the same directory | Passes; the module is not compiled again |
| `-Werror` build fails on a warning, then runs again unchanged | Fails again |
| Strict failure, one lenient build, then strict, all in one directory | Passes; the lenient build saved the module |
| Warning in the C generated for a `capi` import, with `-Werror` only | Passes, and passes again on rerun |
| Same with `-Werror -optc-Werror` | Fails, and fails again on rerun |
| Warning while a `.hsc` module is processed, with both flags | Passes |
| Same with `--hsc2hs-options=--cflag=-Werror` added | Fails, and fails again on rerun |
| Clean `.hsc` module and a threaded executable with both flags | Passes |
| Unused dependency with `-Wunused-packages` and `-Werror` | Fails, and fails again on rerun |
| `-Wincomplete-record-selectors` on a direct read, a composition and `map field` | Reports each one |

Warnings in the working tree, from a type-check-only pass over every module:

| Warning | Count | Where |
|---------|-------|-------|
| Unused imports, visible | 2 | `app/Main.hs` |
| Unused imports, hidden | 862 | 27 test files, 842 of them in 15 files |
| Defaulted type | 1 | `src/Smoke/Definitions.hs`, `statsHit` |
| Shadowed name | 2 | `test/Test/Metrics.hs`, `test/Test/Waves.hs` |
| Unused binding | 2 | `fsManifest` in `test/Test/GatedPublish.hs`, `srcDir` in `test/Test/Ecosystems.hs` |
| Record update that can fail | 1 | `test/Test/DiskSpace.hs` |
| Unused dependency, new flag | 3 | executable: `optparse-applicative`, `toml-parser`; tests: `QuickCheck` |
| Unsafe field read, new flag | 21 | 15 in `test/Test/CheckPlan.hs`, 4 in `test/Test/CLI.hs`, 2 in `test/Test/Policy.hs` |

`-Wcompat` and `-Wredundant-constraints` report nothing. gcc's `-Wall -Wextra` reports nothing for `StatVfs.hsc` or for the scratch versions of the two `.hsc` modules that `replace-c-shims-with-haskell` adds. An optimized release build has not confirmed these counts yet, and they predate that change.

## Goals / Non-Goals

**Goals:**

- No commit can add a compiler warning.
- Everyday dev builds stay usable with a half-finished edit.
- Reading a `PlannedWork` or `GitOps` field from the wrong constructor is a type error in every flavor.

**Non-Goals:**

- A separate gate step that parses compiler output. It would miss modules that are already built.
- Reshaping the ten other types with partial fields. The new warning covers unsafe reads of them.
- Changing which paths `update` checks, stages, commits or rolls back.

## Decisions

### D1. Enable warnings in the package, make them errors in the release flavor

`common warnings` in the `.cabal` file becomes:

```
ghc-options:
    -Wall
    -Wcompat
    -Wredundant-constraints
    -Wunused-packages
    -Wincomplete-record-selectors
    -fwrite-ide-info
```

The library adds `cc-options: -Wall -Wextra`. The test suite loses `-Wno-unused-imports`. In `scripts/with-flavor`, the release flavor adds `--ghc-options="-Werror -optc-Werror"` and `--hsc2hs-options=--cflag=-Werror`.

- Warnings print in every flavor, but only release fails. Release is the only flavor that needs to: the gate builds all components with it before the coverage step compiles the same sources.
- The repository has no C sources, but C is still generated: by GHC for `capi` imports, and by `hsc2hs` for `.hsc` modules. `-optc-Werror` covers the first and the `hsc2hs` option covers the second.
- Cabal passes `cc-options` to `hsc2hs` but not to the `capi` code, which therefore gets gcc's default warnings only. That is enough to report a deprecated function or a discarded `const`.
- `-Werror` in the `.cabal` file was rejected because `just test` would then refuse a half-finished edit.
- A Cabal flag was rejected as a second switch for something the flavor already decides.
- Deprecations are not exempt. Dependencies are bounded and move only when the contributor runs `cabal update`.

### D2. Every build in the release directory is strict

A lenient build in `dist/release` would hide a warning from later strict ones. `scripts/with-flavor` is the only documented way to build there, and it always adds the strict flags. The remaining gap is the changeover: directories built before this change hold modules that were never checked. The rollout therefore runs `just clean release` once, and `CONTRIBUTING.md` says to do the same after changing the warning set.

### D3. Reshape `PlannedWork` around payload types

```haskell
data PlannedWork
  = PlannedGitMv EbuildVersion
  | PlannedDeps DepsWork
  | PlannedChannels ChannelsWork
```

`DepsWork` holds the nine `pd…` fields and `ChannelsWork` the three `pch…` fields, with names and comments unchanged. Most code matches on the constructor already and only gains the payload's name. `PlannedGitMv` loses the label `pgRemote`, which no code uses; a comment replaces it.

`applyDepsAndAssetsFromPlan` takes one `DepsWork` in place of eight separate arguments. Three of those are adjacent `[EbuildVersion]` lists (local, content fix, force full) that a caller could swap without an error. It has two callers:

- `applyNeedsWork` passes the planned value on. It keeps reporting `pdRefused` itself, after the call.
- The live-plan path in `Update.Apply.Materialize` builds a `DepsWork` with no refused versions and no hypothetical provider, which matches what it passes today.

`classifyPackageUnits` also takes a `DepsWork`. Its caller already handles the other two constructors.

`Update.Apply.Materialize` then imports `Update.Apply.Plan`. That module imports nothing under `Update.Apply`, so there is no cycle.

### D4. Make candidate signing an optional part of `GitOps`

```haskell
data GitOps = GitOps
  { -- the five shared operations, unchanged
    goCandidate :: Maybe CandidateOps
  }

data CandidateOps = CandidateOps
  { coRunner :: CommandRunner,
    coSign :: FilePath -> OverlayTarget -> OverlayCandidate -> Text -> IO (Either Text SignedCandidate)
  }
```

Production sets `goCandidate = Just …`. The 41 test stand-ins set `Nothing`, which is what their plain constructor means today.

- Two payload types, one per constructor, were rejected. They would repeat the five shared operations under different names.
- Three places match the candidate constructor but use only `goPathsDirty`: `egencacheUnitPaths` in `Commit.hs`, the prune check in `Prune.hs`, and the pre-existing-changes check in `OverlayWrite.hs`. They must still run only when `goCandidate` is set. Reading `goPathsDirty` directly would compile, but would turn those checks on for plain stand-ins.

### D5. Fix each warning in the code

- **Test imports.** Remove what GHC names, rebuild, and repeat until nothing is reported, because removing one import can expose another. Any helper script stays out of the repository.
- **Unsafe field reads.** Match on the constructor. When a value is something else, the assertion fails with a message that shows the value, so a wrong result does not surface as a missing-field exception.
- **The failing record update** in `DiskSpace.hs` disappears with D3, because the helper returns a `DepsWork`.
- **The rest.** Annotate the defaulted type, rename the shadowing names, and delete the unused field, binding and imports.

### D6. Reject per-file compiler options in hlint

A new `.config/hlint.yaml` restricts `OPTIONS_GHC` flags to none, and the hlint step passes it with `--hint`. With the pinned hlint, the restriction flagged `-Wno-…` and `-Wwarn` pragmas and the default hints still ran. No source has such a pragma today.

- The file joins the hlint step's cache inputs, so editing it reruns the step. It also sits under `.config/`, so the workspace steps rerun too, as for the other tool configurations.
- hlint cannot see options in the `.cabal` file or `scripts/with-flavor`, and the step does not select the three `.hsc` files. The written rule covers those.

### D7. Compile the progress probe strictly

`scripts/test-progress-terminal` adds `-Wall -Werror` to its `ghc` call. It compiles into a new temporary directory each time, so nothing stale can hide a warning. A gate step was rejected because the script needs tmux and is run by hand.

## Risks / Trade-offs

- [A dependency update deprecates something and blocks an unrelated commit] → Intended. The failure names the function, and updates happen only on request.
- [The `GitOps` rewrite turns a check on or off for a stand-in] → D4 names the three places. The existing apply, prune and publish tests cover both shapes and must pass with no change to their assertions.
- [The import cleanup hides a real change in a large diff] → Import lines and behavior are edited in separate task groups, and test assertions change only for the 21 field reads.
- [A `DepsWork` field is filled with the wrong list during conversion] → Both callers name every field, and the plan and rebuild tests check each list.
- [New code from `replace-c-shims-with-haskell` adds warnings] → Task 3.1 counts again after that change is committed.
- [A later Cabal also passes `cc-options` to the `capi` code] → The project's kind of `capi` import was clean under `-Wall -Wextra` in a spike. Do not add `-Wconversion`, which GHC's own headers fail.

## Migration Plan

1. Start after `replace-c-shims-with-haskell` is committed and archived.
2. Reshape the types, then fix the warnings, then switch on the gate. Every step leaves a tree that builds and passes its tests.
3. Run `just clean release` before the first strict build, so that every module is checked.

To roll back, remove the strict flags from the release flavor. The cleanup and the new types do not depend on them.
