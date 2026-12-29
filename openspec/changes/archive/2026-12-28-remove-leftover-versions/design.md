# Design

## Context

See proposal.md for the reasons. What the code does today:

- `runPruneUnit` (`src/Update/Apply/Prune.hs`) deletes versions outside a planned set, asks `committedKeepPVs` which others the committed ebuilds still need, smoke tests the rest and commits. `DepsAndAssets` packages and `claude-code-bin` use it at the end of their own work.
- `bun-bin` keeps a pinned version through `GitMvAddKeepPin`. Nothing looks at that version again later.
- A package whose plan is `PlanNeedsWork` holds back the packages that use it (`classifyAdmit`), and they fail when it fails. For `bun-bin` these are `opencode` and `ralph-tui`.
- `update` opens signing, SSH and the smoke session only when some package needs work (`maySign` in `src/Update/Spine.hs`).
- Before each commit, `validateCandidateClosure` refuses a tree in which any ebuild lacks a version that it needs.

Since June, `bun-bin` is the only package that kept a version after its last pin moved: 1.3.14 on 2026-09-12 and 1.4.2 on 2026-10-22, both freed by `opencode`.

## Goals / Non-Goals

**Goals:**

- One decision about leftovers, shared by `outdated`, the plan phase and the last step.
- No new ordering between packages.

**Non-Goals:**

- A general mechanism for work after the last package. The step serves this one purpose.

## Decisions

### D1. One function decides what is a leftover

Its inputs are a package's non-live versions and the keep-set for `[newest]`. `outdated` and the plan phase get the keep-set through `readKeepPVs`, the last step through `runPruneUnit`. Reading the keep-set means reading every committed ebuild, so it happens only for a package with more than one non-live version. Today that is `bun-bin` alone.

It covers every policy with `GitMvAndManifest` and no channels. There is no list of package names.

### D2. Leftovers travel beside the plan results, not in them

The plan phase returns a map from package to leftovers next to the `PackagePlanResult`s. A leftover as `PlanNeedsWork` would make `opencode` and `ralph-tui` wait for `bun-bin` and fail with it. With the separate map, `classifyAdmit` and the hypothetical ceilings do not see leftovers at all.

`maySign`, the smoke prerequisites and the `packages.needs_work` counter take both into account. A run that starts with neither work nor leftovers cannot get a leftover later, because only a commit of the run can free a version. So nothing is set up in vain, and nothing is missing when the last step needs it.

### D3. The last step runs inside the apply pool

When the last package has its outcome, and while the pool is still open, it gets one removal for each selected package that D1 covers and that did not fail. A package that has one version then ends at once. Its versions are counted only at this point, because Bun's own update can add a version beside a pinned one in the same run. Each removal computes its leftovers again from `HEAD` and calls `runPruneUnit` with the newest version as the planned set. It takes an execution slot like other work, and checks `pcStopStarting` first. If the run is stopping, it ends without an outcome. Removals run side by side, as far as the slots allow.

Inside the pool, the slots, disk admission, repository locks and publish control are still connected. After it they are not. When no package has other work, `applyOverlayFromPlan` skips the pool today, so it also has to start for leftovers alone.

*Alternatives:*
- On Bun's own turn in the next run: about the same amount of work, because admission and Bun's delayed commit need special cases. It also leaves the version for one more run.
- A second turn for Bun while other packages run: needs edges in both directions between Bun and `opencode`.

### D4. Other packages keep their own prune

`DepsAndAssets` packages still make one attempt, inside their own work, as `runtime-lanes` says. The last step would need their planned versions, which are not known for a package without work. No such package has had this delay since June.

### D5. Removals become output lines

`SuccessLine` gets a second form for a removal, as `OutdatedLine` already has, and both print through one function. `runPruneUnit` builds the lines from the versions it deleted. Its callers no longer drop a successful prune when version units also succeeded.

A removal's lines join the package's existing success. If the package was soft-skipped as current, the success replaces the skip, so that no "already at latest" message contradicts the printed line. The package counters of the run metrics then stay correct.

### D6. Progress

`mhSuccess` counts a row as a finished package, so reopening a finished row would count it twice. The removal gets its own way to show a row: it has steps and waits, but the header's counts ignore it.

### D7. Check cache

After a removal, the package's entry is stored again for the new directory contents, as after a version update. Stored plans of `opencode` and `ralph-tui` depend on the contents of `bun-bin`'s directory, so the next run plans both again.

## Risks / Trade-offs

- [A package pins a removed version again] → Its update stops and names the missing version. The ebuild can be restored from Git by hand. This is already so for versions that were renamed away, and has not happened since August.
- [Someone uses a removed version directly] → An installed copy stays, but it cannot be reinstalled from the overlay. An unpinned Bun version already disappears with every ordinary update.
- [A kept version fails its smoke test for another reason] → The removal is held, and every run that selects the package tries again and exits with `1` until it is fixed. Other prunes behave the same way.
- [Someone wants to keep an old version] → `outdated` lists it before it goes. `--exclude` leaves the package alone for one run.
- [Removals run while nothing else does] → The first real removal, on 2026-12-28 with two kept versions, took about three minutes for the four smoke runs. As the only work of its run, it also waited about four minutes for the smoke setup (tree snapshot, probes, compile cache), which other work would have shared.
