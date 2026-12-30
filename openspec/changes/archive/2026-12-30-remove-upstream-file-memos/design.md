# Design

## Context

See `proposal.md` for the motivation. This describes the code as of `da0dd69`.

```
planGo, fetchGoModVersion    --> withGoModCache ------------+
bunProbe, materialize (Bun)  --> withBunEnginesSuccessCache +--> fetchFileAtTag --> store --> GitHub
planCargo                    --> memoFetchCargo/Toolchain --+
sbcl.version, uv, pdm, gates -------------------------------+
```

`fetchFileAtTag` in `src/Update/UpstreamFile.hs` remembers each result of the run by commit, or by tag when the commit is not known. A missing file and a failure are remembered too. Only an answer that the GitHub latch refused is not.

What the caches in front of it save:

| Cache | Key | Lasts for | Requests saved | Other work saved |
|---|---|---|---|---|
| `withGoModCache` | owner, repo, tag, subdirectory | the run | none | none, it holds the unparsed file |
| `withBunEnginesSuccessCache` | owner, repo, tag prefix, version | the run | none | parsing `package.json`, about 0.15 ms for the 7 KB one of opencode |
| `memoFetchCargo`, `memoFetchToolchain` | tag, subdirectory | one plan | none | none, they are never hit (D2) |

### Why no run gives an old file today

The wrong order would be: read a file at the commit of a cached plan, list the tag at another commit, read the file again.

- Every planner lists the tags before its first read, and a successful listing is kept for the run.
- Listings happen only in the check of `outdated` and in the plan phase of `update` and `rebuild`. After that, `update` and `rebuild` only read.
- Consumers that wait for `dev-lang/bun-bin` use the plan they already have. `overlay-apply-waves` forbids listing again for them.
- `applyDepsAndAssets` can plan again while it applies, but only tests reach it.
- No two packages share an upstream repository.

A script against the compiled library did the three steps 20 times for each reader. `go.mod` and Bun gave the old answer in 20 of 20 rounds. `Cargo.toml` and a plain file read gave the new one in 20 of 20.

## Goals / Non-Goals

**Goals:**

- One place that remembers upstream files.
- Tests that fail when someone puts a cache by tag in front of any file read, or one lock around all of them.

**Non-Goals:**

- A new operator-visible behavior.
- Changing the reader itself.

## Decisions

### D1: The planner operations call the reader directly

In `productionDepsPlanOpsWithLatch`:

```haskell
        dpoFetchGoMod = fetchGoModAtTag files,
        dpoFetchBunEngines = fetchBunEnginesAtTag atVersion,
```

`withGoModCache`, `cachedFetch` and `withBunEnginesSuccessCache` go away. `withListVersionsSuccessCache` stays and takes over the body of `withSuccessCache`, which then has no other user.

`GoModKey` stays as the argument of `GoModFetcher`. Its comment stops calling it a cache key, and it no longer derives `Ord`, which only the cache needed.

Alternatives:

- **Leave the caches alone.** No run is wrong today. But they stay a trap for the first change that lists tags later in a run, and a reader of the code has to work out which cache counts.
- **Add the commit to their keys.** They would then repeat what the reader does.
- **Remove only the `go.mod` cache.** The Bun cache has the same fault.

### D2: The Cargo caches go too

`planCargo` passes `dpoFetchCargoToml` and `dpoFetchRustToolchain` straight to `probePolicyTagFloor` and `applyRustToolchainFloor`.

The two caches are never hit. `probePolicyTagFloor` runs once for each version and has its own cache of parsed files (`weCache` in `src/Update/Cargo/Msrv.hs`), with the same subdirectory as its key. `applyRustToolchainFloor` tries each directory once.

They cannot give an old file, because one plan lists the tags first. They go because they do nothing.

### D3: Failures and refused answers

| | Before | After |
|---|---|---|
| `go.mod` missing or failed | remembered by the cache and by the reader | remembered by the reader, with the same text |
| `go.mod` refused by the latch | the refusal is remembered | the latch is asked again and refuses again, without a request, because it never resets in a run |
| Bun failed | only the reader remembers it | the same |
| Bun refused by the latch | not remembered | the same |
| Cargo failed or refused | ends the plan | the same |

A second read of a file in one run still changes no counter and writes no event.

### D4: Where the promises live

`go-tree-lanes` promises two things about the `go.mod` cache: that unrelated files do not wait for each other, and that a fetched file is not fetched again. Both move to `upstream-files` and cover every file.

The second one is partly there already: a file that was stored by commit is read from the store. What is missing is a file that could not be stored, because its commit is not known or the store cannot be written. The new requirement says so. Its wording, "at that commit or tag", allows a second request when a later listing gives the tag another commit.

The rule that a later listing wins gets no spec text. No command can show it, so it is a rule of the code: the comment at `noteCachedTags` states it and D5 tests it.

Alternatives:

- **Leave the text in `go-tree-lanes`.** It says "when used", so it would stay true, but about something that does not exist.
- **Remove it without a replacement.** The promise is real and worth a test.

### D5: Tests

All are in `test/Test/UpstreamFile.hs`.

- **A listing after a read** (new). It goes through `productionDepsPlanOpsWithLatch` with the fake GitHub, whose files differ between commits A and B. For each operation: report A with `dpoOnCachedTags`, read, list B with `dpoListVersions`, read again. The first answer has to be A's and the second B's. The table has all six operations that read files: `dpoFetchGoMod`, `dpoFetchBunEngines`, `dpoFetchCargoToml`, `dpoFetchRustToolchain`, `dpoFetchSbclVersion` and `dpoFetchFile`. The first two fail on today's code every time, without threads or timing.
- **A slow file does not hold up another one** (new). The fake GitHub holds the request for `go.mod`. A read of `package.json` has to finish within a time limit while the first request is still held. It passes today. A reader with one lock for all files would pass every other test, so this one has to be seen failing once with such a lock.
- **A file that is not stored is requested once.** "Unlisted Tag" and "Unusable Store" each read their files a second time and expect no further request.

These tests go away with what they test: "Go Mod Cache Concurrent Distinct Keys" and "Go Mod Cache Hit No Refetch" in `test/Test/Lanes.hs`, and "successful bun probe is cached; Left is retried" in `test/Test/CheckPlan.hs`. The first one checks only the wrapper around a fake reader, so nothing tests the promise for real reads today.

A test of a whole `outdated` or `update` run is not possible, because no run reaches the wrong order.

## Risks / Trade-offs

- [Bun's `package.json` is parsed again for each use] → A few uses for each version, at about 0.15 ms each.
- [A later change needs a parsed result many times] → It can keep that result by commit. The first new test fails if it is kept by tag.
- [The removed lines were covered, so the coverage totals can drop slightly] → The gate decides. A floor is not lowered; a missing test is added instead.
- [The follow-up on the Go planner that only tests use edits the same files] → It may be explored in parallel, but its change starts only after this one is archived and committed.
