# Proposal

## Why

`update` keeps an old `dev-lang/bun-bin` version while another package pins it, but nothing removes that version once the pin moves on. Two unused versions have stayed that way since September and October, and every change to the Bun ebuild has to carry them along. Removals are also silent: `update` deletes old versions of other packages without printing it.

## What Changes

- **One rule for old versions.** For the nine packages that `update` handles by renaming an ebuild and that have no release channels, a version stays only if it is the newest or another package needs it.
- **`update` removes the rest as its last step**, after every package of the run has finished. A version that becomes unused during a run is removed in that same run. The versions that stay are smoke tested first, and the removal is its own signed commit.
- **No other package is affected.** None waits for a removal, and none fails because of one.
- **`outdated` lists these versions** as `category/package PV -> removed`.
- **`update` prints every version it removed**, in the same words, for every package that it prunes.

The first run with this change removes `bun-bin` 1.3.14 and 1.4.2.

### Non-goals

- Changing how `DepsAndAssets` packages and `dev-util/claude-code-bin` decide what to remove. They only gain the printed lines.
- Restoring a removed version when a package pins it again. That stays a manual step.
- Removing versions of packages that `update` does not manage, such as `media-fonts/craft-fonts`.
- An option to keep an unneeded version, or to turn the removal off.
- Uninstalling anything on users' machines.

## Capabilities

### New Capabilities

- `leftover-versions`: which versions of a package stay in the overlay, and how `outdated` and `update` treat the rest.

### Modified Capabilities

- `update-apply`: a version unit still leaves other versions alone, but the last step of the run may remove them.
- `update-command`: the version line is no longer the only line a package can print.
- `outdated-command`: the ban on removal lines for `GitMvAndManifest` packages goes away.
- `project-docs`: the README explains the rule and both kinds of output.

## Impact

- **Manager:** `src/Update/Check.hs`, `src/Update/Spine.hs`, `src/Update/Apply.hs`, `src/Update/Apply/{Prune,GitMv,Materialize}.hs`, `src/Update/Types.hs`, `src/CLI/Results.hs`, `src/CLI/Progress.hs`, their tests, and the README.
- **Overlay:** the first run deletes two `bun-bin` ebuilds with their Manifest and cache entries.
- **Output:** most `update` runs print one more line per updated package. A script that reads the output has to expect `-> removed` lines.
- **Run time:** a run that removes a Bun version takes about two minutes longer.
- **Order:** apply this after `check-prebuilt-package-layout`. The two edit different requirements, but both need the full quality gate in the same worktree.
