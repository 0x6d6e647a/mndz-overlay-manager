# Tasks

## 1. Before the work

- [x] 1.1 Confirm that no other session and no `update` is building in `dist/`. Verify that `git status --short` shows nothing but this change's folder, and that `git diff e7d9de0 -- src app test` is empty. If something has changed, check the counts and the list of importers in the design against it first.
- [x] 1.2 Build the release binary of the unchanged code and keep a copy of it outside `dist/` for 5.2. Verify that the copy runs `list`.

## 2. Move the shared code (D1, D4, D5)

- [x] 2.1 Move `Update.Go.Lanes` to `Update.Runtime.Lanes` with `git mv`. Update the `.cabal` file, all imports, the comment in `.config/stan.toml` and the comment on the lane pattern synonyms. Verify that `just build` has no warnings and that `git grep -nE 'Go[./]Lanes' -- . ':!openspec' ':!test/fixtures'` finds nothing.
- [x] 2.2 Move the parts of `Update.Go.Plan` to `Overlay.Version`, `Update.EbuildSelection` and `Update.Deps.Plan`, delete the module, and correct its three outdated comments. Verify that `just build` has no warnings, and that `git grep -nE 'Go[./]Plan' -- . ':!openspec' ':!test/fixtures'` finds only the recorded name in `test/Test/TestOnlyCode.hs`.
- [x] 2.3 Replace `isLiveInventory` and the `newestFirst` inside `versionsFromTags` with the shared functions. Verify that `git grep -nw isLiveInventory -- src` finds nothing and that the tests of `Test.Policy` pass.
- [x] 2.4 Move the two version functions to the new `Update.Runtime.Version` under their new names, with a comment that says what `parseRuntimeVersion` accepts. Verify that `just test "Go Version Parse"` passes with no change to what it expects, and that `git grep -nwE 'compareGoVersions|parseGoVersionToken' -- '*.hs'` finds nothing.
- [x] 2.5 Move `versionTag` and `githubCloneUrl` to `Update.GitHub`. Verify that `git grep -nE '^import +Update\.Go\.' -- src ':!src/Update/Go'` finds exactly the five imports that the design lists under Goals, and that `just test` passes.

## 3. Rename the fields (D2)

- [x] 3.1 Rename `ltGoReq`, `vcGoReq` and `goReqMeetsCeiling`, and the local names in the lanes module that follow them. Leave the stored key for 4.1. Verify that `just build` has no warnings and that `git grep -nwE 'ltGoReq|vcGoReq|goReqMeetsCeiling|goReq|goCeiling' -- src test ':!test/fixtures'` finds only the local name in the cache reader.
- [x] 3.2 Rename the prefix `glp` to `rlp` in all `*.hs` files. Verify that `git grep -nE '\bglp[A-Z]' -- '*.hs'` finds nothing, that `just test` passes, and that `git diff e7d9de0 --stat` lists neither `test/Test/TestOnlyCode.hs` nor `test/fixtures/`.

## 4. Raise the cache version (D3)

- [x] 4.1 Rename the stored key to `runtime_req` in writer and reader, raise `checkCacheVersion` to 3 and say why in its comment. Add the test that sends a plan with a lane requirement through the file. Verify that it passes, and that it fails while only the writer uses the new key (undo that afterwards).
- [x] 4.2 Let the test for an old cache version run for versions 1, 2 and 4, and rename it to match. It covers both scenarios of the new `check-cache` requirement. Verify that it passes, and that it fails for version 2 while `checkCacheVersion` is 2 (undo that afterwards).

## 5. Quality gate

- [x] 5.1 Run `just clean release`, `openspec validate move-shared-code-out-of-update-go --strict` and `just check`. Verify that all pass, and that the change lowers no coverage floor and adds no exception for stan, weeder, coverage, the test-only code limit or compiler warnings.
- [x] 5.2 While no other command runs, run `outdated --refresh` with the binary of 1.2, keep a copy of the cache file, then do the same with the new binary. Verify that both print the same report. Compare the two cache files with a short script: apart from the version, the key `runtime_req` and the check times, they must be equal. If they differ because upstream published something in between, run both again.
- [x] 5.3 Put the copy of the old cache file back and run `outdated` with the new binary twice. Verify that the first run logs one warning that names the file and version 2, and that the second logs none.

## Workflow follow-up

- Archive the change and merge the `check-cache` delta. Check that the old requirement title is gone from `openspec/specs/check-cache/spec.md`.
- Commit it as one commit. This is the last of the four changes that began with `remove-unused-go-planner`.
