# Tasks

## 1. Before the work

- [x] 1.1 Confirm that no other session and no `update` is building in `dist/`. Verify that `git status --short` shows nothing but this change's folder, and that `git diff da0dd69 -- src/Update/UpstreamFile.hs src/Update/Go/ModFetch.hs src/Update/Deps/Plan.hs src/Update/Cargo/Msrv.hs` is empty. If one of them has changed, check the design against it first.

## 2. Tests for the reader (D5)

- [x] 2.1 Add the test of a listing after a read, with all six operations. Verify that on the unchanged code `dpoFetchGoMod` and `dpoFetchBunEngines` fail with the old answer, and that the other four pass.
- [x] 2.2 Add the test that a slow file does not hold up another one, with a time limit. Verify that it passes, that it fails when `fetchFileAtTag` takes one lock for all files, and that it passes again after that lock is undone.
- [x] 2.3 Let "Unlisted Tag" and "Unusable Store" read their files a second time. Verify that both pass and that neither sees a further request.

## 3. Remove the caches (D1, D2)

- [x] 3.1 Remove `withGoModCache` and `cachedFetch` from `src/Update/Go/ModFetch.hs`, let `dpoFetchGoMod` call the reader, and correct `GoModKey` as in D1. Remove the two "Go Mod Cache" tests from `test/Test/Lanes.hs` and the section heading that names the cache. Verify that the `dpoFetchGoMod` row of 2.1 passes.
- [x] 3.2 Remove `withBunEnginesSuccessCache`, move the body of `withSuccessCache` into `withListVersionsSuccessCache`, and remove `testBunEnginesSuccessCache` from `test/Test/CheckPlan.hs`. Verify that every row of 2.1 passes and that `testListVersionsSuccessCache` still passes unchanged.
- [x] 3.3 Remove `memoFetchCargo`, `memoFetchToolchain` and `memoVar` from `planCargo`. Verify that the Cargo tests in `test/Test/CheckPlan.hs` and the "Cargo.toml" cases of `test/Test/FailedFetch.hs` and `test/Test/StoredFiles.hs` pass unchanged.
- [x] 3.4 Verify that `grep -rnE 'withGoModCache|withBunEnginesSuccessCache|withSuccessCache|memoFetchCargo|memoFetchToolchain' src test` finds nothing, and that `README.md`, `CONTRIBUTING.md` and `AGENTS.md` do not mention a removed cache.

## 4. Quality gate

- [x] 4.1 Run `openspec validate remove-upstream-file-memos --strict` and `just check`. Verify that both pass, without a lowered coverage floor and without a new exception for stan, weeder, coverage or compiler warnings.

## Workflow follow-up

- Archive the change and merge its two spec deltas. Check that `go-tree-lanes` no longer has the requirement about the go.mod cache and that `upstream-files` has the two new ones.
- Commit it before the follow-up on the Go planner and the apply path that only tests use creates its own change.
