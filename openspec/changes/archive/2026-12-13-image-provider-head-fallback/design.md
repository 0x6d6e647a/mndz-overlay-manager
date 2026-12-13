# Design

## Context

See proposal.md for the incident. At `cbd3d57` the coupling is in four places.

1. **Gate keys.** `Spine.runAfterPlan` puts bun-bin, qlot and node-gyp into `meGateEnsureOnFiles` when they need work and the image will emerge them. node-gyp also gets a bootstrap image (`bootstrapNodeGyp`), and every other full-path unit waits for the final ensure (`imageWaitKeys`).
2. **Settling.** In `Apply.runAdmitPool`, node-gyp and qlot signal the image when their whole unit returns: gate, publish and commit (`Apply.hs:663`). The first hard-fail runs `signalGateDone key (Left msg)`, which clears the pending set and sets `filesReady` to that message. `runEnsure` then calls `meImagePrerequisiteFailed` and `failEnsureWork`, so every waiter gets the provider's text. `bootstrapMissing` fails the waiters the same way when node-gyp cannot start. bun-bin signals after its file work and before `gatePendingGitMv` (`Apply.hs:648`). Its gate runs while `docker build` may already be reading the worktree.
3. **Floors.** `runEnsure` re-reads floors at ensure time from the start-of-run classify and plan results. `bunFloorForEnsure` and `qlotFloorForEnsure` prefer a planned GitMv remote over the overlay scan. node-gyp's floor is always a live overlay scan.
4. **Union.** `ensureDefaultTag` unions `image.json`'s satisfies with the needed floors before it loads the overlay metas. A recorded overlay-atom version that the overlay no longer has makes `resolveNeededInstalls` fail.

`holdUnitAs` returns `half-applied = False` both after a successful rollback and when the hold could not roll back (`Publish.hs:420-421`), so the outcome alone cannot tell whether the overlay is clean. `testFailedGateKeyClearsImage` in `test/Test/Apply.hs` asserts the current cascade.

## Goals / Non-Goals

**Goals:**
- Keep the single shared image, one ensure per run, the bootstrap image and the delayed bun-bin commit.
- Decide each provider's effect on the image from the overlay's real state, not from its outcome text.
- Leave the provider's own outcome, held entry and messages unchanged.

**Non-Goals:**
- No new outcome constructor, no change to `ApplyHardFail` flags, no held-entry schema change.
- No second ensure path or separate image after a provider failure.
- No change to the overlay wait-edge cascade for bun-bin's withheld consumers.

## Decisions

### 1. Replace the files result with per-provider settlement

`filesReady :: MVar (Either Text ())` becomes a settlement result for the image:

```
ProviderSettled
  = ProviderOk                      -- gate passed (bun-bin) or committed
  | ProviderFailedClean             -- failed; package dir and cache match HEAD
  | ProviderFailedDirty [FilePath]  -- failed; these paths differ from HEAD
```

`signalGateDone` keeps its pending set. Each provider is removed from the set when it settles, whether it succeeded or failed cleanly. The image is released when the set is empty. Each provider that failed cleanly is recorded in a `failedProviders` set that is passed to the image ensure. The first `ProviderFailedDirty` settles the image as failed, as `Left` does today, with the new message from decision 6.

`bootstrapMissing` (node-gyp could not start) and a node-gyp bootstrap-image failure go through the same clean check. Normally they settle as `ProviderFailedClean`, so ensure proceeds. The same holds for any image provider whose setup failed before it was admitted to run.

A disk-stall refusal of a provider is not special. The refusal comes before the provider writes the overlay, or at its gate, where the hold rolls it back. So it settles as `ProviderFailedClean` unless the hold could not save, and the image's waiters run.

*Alternatives.* Releasing the image after file work only (option b) was rejected: node-gyp's deps tarball is not published yet, the build would race the rollback, and `image.json` could record a version that is rolled back. Split images and "the image never waits on providers" were rejected for this change (proposal Non-goals). The second is the follow-up for the latency cost.

### 2. The clean check uses git status on the provider's own paths

After the provider's unit returns, and under the overlay lock, run `goPathsDirty` on `overlayPackageRelDir provider` plus a pathspec for its md5-cache entries (`metadata/md5-cache/<category>/<pn>-[0-9]*`, so another package whose name starts with `<pn>-` does not match). Each pathspec is checked on its own, so the result names the ones that differ; a failed `git status` counts as dirty. This catches modified, staged, untracked and deleted files. It is the same check the spine's dirty preflight runs before mutate, so a provider that passed that preflight and then rolled back cleanly passes here. At this point no other unit writes to the provider's package directory, because the provider's unit has finished.

*Alternative.* Trusting the hold result was rejected, because the flags cannot tell a rollback from a failed capture (Context). Fixing those flags is out of scope.

### 3. bun-bin signals the image after its gate

In the delayed-commit path, move `signalGateDone bunKey (Right ())` from after `runDelayedGitMvFiles` to after `gatePendingGitMv` returns a passed gate. A failed gate settles through decision 2. The disk edge `NodePackage bunKey -> NodeImage`, which keeps bun-bin's commit waiting for the image, is registered only after the gate returns. After a failed gate the edge stays too, because bun-bin's held outcome is presented after ensure and its withheld consumers wait for it. bun-bin still leaves the image's blockers before it waits on the image, so the two never wait on each other. `finishDelayedCommit` is unchanged: it commits after ensure, or presents the held outcome.

### 4. Ensure floors drop units that cannot run

`ImageEnsure` gains the `failedProviders` set. In `Spine.runEnsure`, before computing floors:

- remove the failed providers' plan and classify results from `plansForFloors` and `classifyForFloors`;
- remove the results of consumers that `asWithheld` maps to a failed provider.

The GitMv floor readers then find no planned remote for a failed bun-bin or qlot, and fall back to the overlay scan at `HEAD`. node-gyp's floor already comes from the scan. Status lines (`ensuringMaterializeImageStatus`) are sent only to surviving full-path keys. When `failedProviders` is empty, the floors are exactly today's.

### 5. Cap recorded overlay-atom versions in the union

`ensureDefaultTag` loads the overlay metas for bun-bin, qlot and node-gyp before it unions. For each of `nfBun`, `nfQlot` and `nfNodeGyp`, the recorded value counts only up to the newest non-live overlay version of that atom. When the overlay has no non-live version of the atom, the recorded value is kept and ensure fails as unsatisfiable, as it does today. The reuse check (`floorsSatisfy`) is unchanged: a recorded version above the overlay's still satisfies a lower need. The cap applies to both the default sidecar and the node-gyp bootstrap sidecar, since both go through `ensureDefaultTag`.

### 6. Waiters blocked by a dirty provider get their own message

`failEnsureWork` takes the message from a new helper in `Update.OverlayWaves`, next to `overlayProviderCascadeMessage`:

```
not started: the materialize image needs dev-build/node-gyp, which failed and
left changes in dev-build/node-gyp, metadata/md5-cache/dev-build/node-gyp-13.2.0;
see dev-build/node-gyp's error, restore those paths and rerun
```

`meImagePrerequisiteFailed` records the same message, so `prepare` fails later admissions consistently. Real ensure failures keep their existing `ensureFailedMessage`.

### 7. Image counter and fallback warning

The spine sets the `image` counter to `failed` when ensure returns `Left` and when the image's prerequisite fails (both paths call `recordEnsure (Left …)`). When `failedProviders` is non-empty, `runEnsure` logs one warning per provider before it ensures, through the same logger the spine already uses for warnings. The warning names the provider, its planned version and the `HEAD` version from the floor reader.

## Risks / Trade-offs

- [Image waiters now also wait for bun-bin's gate] → bun-bin is a `-bin` package with short gates. Removing waits on successful providers is the recorded follow-up.
- [An operator edits a provider's directory mid-run, so the check reports it dirty] → Waiters fail with the exact paths, and the dirty preflight already requires those paths clean at start.
- [The fallback image lacks the held provider's new version] → The next run rebuilds once the provider passes (existing newer-overlay rule). That costs at most one extra build.
- [The capped sidecar records a lower version than the image contains] → The record is conservative: satisfy checks stay true, and the next build installs the overlay's version.
- [bun-bin passes its gate, the image builds, then a stale re-gate fails and rolls back] → The cap keeps later rebuilds satisfiable. This run's image still has the newer bun, which is harmless.
- [A scheduler deadlock or double-settle] → The pending set is changed only under its MVar, `tryPutMVar` settles once, and the tests run at one and at several slots, including the disk-stall path.

## Migration Plan

No configuration, sidecar schema or held-entry change. Reverting the change restores the cascade without touching recorded state.
