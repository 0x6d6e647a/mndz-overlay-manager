# Design

## Context

See `proposal.md` for the outage and the numbers behind this change.

- Every upstream file read goes through `fetchFileAtTag` in `src/Update/UpstreamFile.hs`. Its callers know the owner, repository, tag and path, but not the commit.
- `listUpstreamVersions` in `src/Update/Deps/Plan.hs` gets each tag's commit from the tags endpoint (`upCommit`). The list is remembered for the run.
- A plan from the check cache holds the commits of its local and planned versions (`utKnown`). `src/Update/Check.hs` and `src/Update/Apply/Plan.hs` report them through `dpoOnUpstreamTags`, which does not say which repository they belong to.
- `update` reads `go.mod`, `sbcl.version` and Bun's `package.json` again when it writes an ebuild, also when the plan came from the cache.
- `src/Update/GitHub.hs` already reads files from the contents endpoint in two places: `fetchCommittedCargoLock` and `fetchHasRepoFile`. Both use the resolved token and stop at a rate limit through the run's latch.
- `api.github.com` answers HTTP 404 for a missing file, a missing repository and an unknown tag or commit. It accepts a commit or `refs/tags/<tag>`.
- `raw.githubusercontent.com` accepts a commit in place of the tag.

## Goals / Non-Goals

**Goals:**

- One code path decides where a file comes from, whether it is stored, and what is recorded. The planners do not change.
- One function builds the API request for a repository file.
- No test can write into the operator's store by accident.

**Non-Goals:**

- Replacing the existing caches that last for one run (`withGoModCache`, the Cargo and Bun memos).
- Making file reads part of the decision whether a run needs the API.
- Pacing requests to stay under GitHub's per-minute limit.

## Decisions

### D1. One reader per run

`src/Update/UpstreamFile.hs` gets a handle that is created once per run. It holds the HTTP runner, the latch, the token, the store, the known tag commits, the results of this run, and the metrics. `fetchFileAtTag` takes this handle instead of the runner and the token.

```
 owner, repo, tag, path
          |
          v
  commit known? ---no---> request by tag ------------+
          | yes                                      |
          v                                          |
  stored and intact? --yes--> use it (reused)        |
          | no                                       |
          v                                          |
  request by commit                                  |
    token: api.github.com                            |
    none:  raw.githubusercontent.com                 |
          |                                          |
          v                                          v
  store it if it was fetched                  never store it
          |                                          |
          +-------------> record the event <---------+
```

All three results are remembered for the run, including failures, so one file gives one event. They are remembered by commit, or by tag when the commit is unknown, and looked up before the steps above. A tag whose commit changes during the run, because a live listing replaced what a cached plan said, therefore never gets the file of the old commit. When two threads ask for the same file at once, the first result wins and only that one is recorded.

`productionDepsPlanOpsWithLatch` creates the handle, because it already has every part except the store. `outdated`, `update` and `rebuild` all use it.

Alternative: put the store into the shared HTTP client, keyed by URL. Rejected because the client would have to know which URLs name a commit.

### D2. One API request for a repository file

`src/Update/GitHub.hs` gets one function that reads a file at a ref with the media type `application/vnd.github.raw+json`. It encodes each path segment, uses the latch, and returns the bytes or the existing error type. The reader, `fetchCommittedCargoLock` and `fetchHasRepoFile` all call it. The last two keep their results and do not use the store.

The reader maps HTTP 404 to a missing file and every other error to a failure, as before.

A second function next to it reads a file from the CDN, without the token and without the latch. It encodes the tag and the path too. For ordinary tags the URL is the same as before.

Alternatives: GraphQL returns many files in one call, but the planner learns the next path only from the previous file, the shared runner does not retry POST, and a rate limit can arrive with HTTP 200, which the latch does not see. A source archive per version means megabytes for a few kilobytes.

### D3. Tag commits from the listing and from cached plans

The reader keeps a map from owner, repository and tag to a commit. Two places fill it:

- the version listing, after each successful call;
- a new operation in `DepsPlanOps` that takes the update source and the known versions of a cached plan. It is called next to both `dpoOnUpstreamTags` calls for cached plans.

A live listing replaces what a cached plan said. An entry without a valid commit is left out.

Without an entry, the reader requests the file by tag: `refs/tags/<tag>` at the API and the plain tag at the CDN, as today.

Alternative: list the tags when a commit is unknown. Rejected because `update` right after `outdated` would make a call for each package just to find files it already has.

### D4. Stored files

A new module, `src/Update/UpstreamStore.hs`, reads and writes one file per upstream file:

```
<cache>/mndz/overlay-manager/upstream-files/<owner>/<repo>/<commit>/<encoded path>
```

- **Name.** The upstream path is percent-encoded, including `/`, so it is always one file name. A path with `..` cannot leave the directory. A leading dot is encoded as well, so no name is hidden or special. A name longer than 255 characters, which a filesystem would refuse, becomes `sha256-<digest>` of the path. Only a full 40-digit commit is accepted.
- **Content.** The first line is `sha256 <digest>`. The rest is the file as received. A file whose content does not match its digest is treated as absent. Without this, a file cut short by a power failure would be read as a `Cargo.toml` without requirements, in every later run.
- **Writing.** The content goes to a temporary file with a unique name in the same directory, which is then renamed. Two commands can write the same file at once.
- **Problems.** An absent file or directory is a normal miss. Any other I/O error gives one warning per run. After a failed write the run stops writing, so a full filesystem does not cause hundreds of failed attempts. Reading continues.
- **`eclean`.** The directory joins the held entries in the list of places that `eclean` never cleans. This matters when `distfiles-path` is a directory above it.

Text is decoded when it is read, with the same replacement of invalid bytes as now.

Alternatives: one JSON file like the check cache would be rewritten after each run and lost as a whole when damaged. A database adds a dependency. HTTP cache validation still costs one request per file.

### D5. The error names the tag

The reader appends ` (tag v0.23.0)` to the text of a failed read, for both hosts:

```
HTTP 502 from https://api.github.com/repos/storytold/designcraft/contents/crates/engine/Cargo.toml after 6 attempts: Server Error (remaining=4210, reset=1798358519) (tag v0.23.0)
```

The URL stays in the text unchanged, because the failing-host warning finds the affected packages by it.

After a rate limit the latch refuses further requests without sending them. Such a refusal keeps its exact text without a tag, is not remembered and gives no event, because the file was never requested. `outdated` reports the packages that a rate limit stopped after the completed ones. It recognises them by the text of the limiting answer, which can now have the tag at the end.

### D6. Metrics come from the reader

The reader sets both counters to 0 when it is created, adds to them, and writes the `upstream_file` events. The existing `http` spans do not change: they still count attempts, and still hide the repository and path of API calls.

### D7. The store's directory is a required argument

`productionDepsPlanOps` and `productionDepsPlanOpsWithLatch` take the store as an argument. Only `app/Main.hs` works out the default directory. A test that builds these operations must therefore name a directory.

The leak in the check cache has the opposite cause: `openCheckCache` picks the default directory by itself. `testHypoPlanNotCachedUnderOldBunBin` switches to `openCheckCacheAt` with its own temporary directory.

## Risks / Trade-offs

- **[A first run needs about 650 API calls]** → That fits in the 5,000 per hour. It also fits in GitHub's 900 points per minute, but two first runs within a minute would not. The command then exits with 1, and a rerun continues from the stored files.
- **[An API outage now also stops file reads]** → Planning these packages already needs the API to list tags.
- **[A wrong answer would be stored permanently]** → Only complete 2xx answers to a request by commit are stored. "Not found" never is.
- **[The API follows symbolic links, the CDN returns the link's text]** → The API's answer is the correct one. The comparison of real plans in the tasks would show a difference.
- **[Runs without a token still depend on the CDN]** → Stored files reduce how often. This also covers a run that decided it needs no API call and therefore has no token.
- **[The store grows]** → About 100 MB a year. The README says it can be deleted.

## Migration Plan

Nothing to migrate. The first run fills the store. An older build ignores the directory, so going back needs no cleanup.
