# Tasks

## 1. Prepare and smoke the revision

- [x] 1.1 In the configured overlay, confirm `mise-2026.11.14.ebuild` is still the only mise ebuild and that `dev-util/mise/` and `metadata/md5-cache/dev-util/` have no uncommitted changes. `git mv` the ebuild to `mise-2026.11.14-r1.ebuild` and add the `src_prepare` from design Decision 1 between `QA_FLAGS_IGNORED` and `src_configure`. Verify:
  - the unrevised path is gone, and the diff against `HEAD` shows only the rename and the new function;
  - the guard and the `sed` each appear once;
  - `git diff -- dev-util/mise/Manifest` is empty.
- [x] 1.2 From the manager, run `just run smoke --type all mise` against the uncommitted worktree. Require `pass` for the revision in every eligible native and prefix lane, with no `prepare`-phase error in the build logs.

## 2. Publish the revision

- [x] 2.1 With no other changes staged in the overlay index, create the signed commit `dev-util/mise: 2026.11.14-r1` containing only the rename and edit. Do this before regenerating the cache, because `gencache` commits the whole index. Verify `git show --stat HEAD` lists only the two ebuild paths.
- [x] 2.2 Run `just run gencache dev-util/mise` and review its signed `metadata: regenerate md5-cache` commit. Verify:
  - `metadata/md5-cache/dev-util/mise-2026.11.14-r1` exists, and its `DEFINED_PHASES` includes `prepare`;
  - its `_md5_` equals `md5sum` of the revision ebuild;
  - `metadata/md5-cache/dev-util/mise-2026.11.14` is gone;
  - the commit touches no other path.
  - Applied: the operator squashed the cache commit into the revision commit before pushing. The single commit touches only the renamed ebuild and its renamed cache entry.
- [x] 2.3 Push both overlay commits. Verify the overlay worktree is clean and its branch matches its upstream.

## 3. Carry the repair forward

- [x] 3.1 Run `just run update dev-util/mise`. Confirm that mise 2026.12.8 or newer passed its gate on both native lanes, including the plain lane's rust-bin 1.99.1 or the then-current stable, and that it was applied, published, and pushed. Verify:
  - the generated ebuild carries the design Decision 1 `src_prepare` unchanged;
  - its md5-cache `DEFINED_PHASES` includes `prepare`;
  - its `RUST_MIN_VER` is the floor derived from upstream, not a carried value;
  - the revision was pruned, unless the lane plan or a reverse-dependency keep retained it.
- [x] 3.2 In the manager, run `openspec validate fix-dev-util-mise-query-depth --type change --strict` and `just check`, and verify both succeed. Review the planning diff: it should contain only this change's artifacts, with no local paths.

## Workflow follow-up

- If the update in 3.1 is held for a cause unrelated to the recursion limit, keep this change open. Track that cause separately, and archive once a newer PV lands with the repair.
- Archive the change after 3.1 and 3.2 pass. The living specs need no sync (`skip_specs: true`).
