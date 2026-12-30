# Proposal

## Why

The upstream file reader remembers every result of a run and requests each file once. Three older caches still sit in front of it, for `go.mod`, for Bun's `package.json` and for the Cargo files. They save no request, and the first two remember a file by tag instead of by commit. If a run read a file at the commit of a cached plan and then listed the tag at another commit, these two would go on giving the old file, while the reader alone would read the new one.

No current command can get there, because every planner lists the tags before it reads files, and nothing lists tags after packages start to be applied. The first change that breaks this order would get wrong versions without an error. The reader was completed in `da0dd69`, so the caches can go now.

## What Changes

- Remove the run cache for `go.mod`, the run cache for Bun's `package.json`, and the two Cargo caches that last for one plan. The reader becomes the only place that remembers upstream files.
- Keep the run cache for tag listings, which the reader does not cover.
- Move the promise that unrelated files do not wait for each other from `go-tree-lanes`, where it covers only `go.mod`, to `upstream-files`, where it covers every upstream file.
- State in `upstream-files` that a run does not request a fetched file again, also when the file could not be stored.
- Test that every kind of file read follows a listing that comes later in the run, and that a slow file does not hold up another one. No test covers either today.

Results, messages, exit statuses, requests, stored files and metrics stay the same.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `go-tree-lanes`: remove "go.mod cache does not serialize unrelated fetches", because that cache no longer exists.
- `upstream-files`: add that a slow file does not hold up other files, and that a fetched file is not requested twice in a run.

`go-vendor-assets` mentions "the go.mod probe cache (or equivalent fetch)" in one scenario. That stays true and does not change.

## Impact

- **Code:** `src/Update/Go/ModFetch.hs` and `src/Update/Deps/Plan.hs`.
- **Tests:** `test/Test/UpstreamFile.hs`, `test/Test/Lanes.hs` and `test/Test/CheckPlan.hs`. Three tests of the removed caches go away.
- **Documentation:** none. `README.md`, `CONTRIBUTING.md` and `AGENTS.md` do not mention these caches.

## Non-goals

- The cache for tag listings (`withListVersionsSuccessCache`), apart from taking over the helper it shared with the Bun cache.
- The Go planner and the apply path that only tests use (`planGoPackage`, `aePlanOps`, `applyOverlay` and others). They are a separate follow-up.
- The work slot that `cli-concurrency` requires for Go ceiling discovery and that the planner does not take. It belongs to the same follow-up.
- Which results a run remembers. A missing file and a failure still count for the whole run.
