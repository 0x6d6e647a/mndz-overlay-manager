# Design

## Context

See proposal.md for the motivation. The facts that shape the approach:

- Every HTTP caller builds its own connection manager with `newMetricsManager` (ten places). Most then send requests through `httpLbsEither`, which turns any exception into text. Four fetchers in `src/Update/Deps/Plan.hs` call `httpLbs` directly.
- Callers build their own `HTTP <code> from <url>` text from the response, so they cannot know how many attempts were made.
- `tryHttp` catches every exception, including the ones that cancel a thread. A retry loop around it would keep going after Ctrl-C.
- The Cargo planner already separates a missing file from a failed fetch (`CargoTomlFetch`). The Go, Sbcl and `requires-python` paths do not. The Go walk exists twice: `src/Update/Go/Plan.hs` and `planGo` in `src/Update/Deps/Plan.hs`.
- `http-client` counts its response timeout from the end of the request body. The failed `dolt` upload took 116.5 s: about 86 s to send, then the 30 s default.
- GitHub keeps the git tag when a release is deleted. A new release on an existing tag ignores the requested commit.
- GitHub lists a `state`, `size` and `digest` (`sha256:…`) for each release asset.
- In 290 recorded runs, all 57 5xx responses came from `raw.githubusercontent.com` on 2026-12-24. No GET timed out in about 32,000. While retrying that day, 48% of attempts failed.

## Goals / Non-Goals

**Goals:**

- One retry rule in one place, so no caller can forget it.
- The compiler makes every planner handle a failed fetch.
- No test waits in real time or uses the network.

**Non-Goals:**

- Merging the two Go walks.
- Changing how many requests run at once.
- Reading large uploads from disk in pieces. They are held in memory, as before.

## Decisions

### D1. One three-way result for upstream files

A single type says that a file was missing (HTTP 404), failed with a message, or has a body. It replaces `CargoTomlFetch`, `UvFetch` and the `Either` results of the `go.mod` and `sbcl.version` fetchers. One function fetches a file at a tag and serves all of them, including Bun's `package.json`.

- The Go and Sbcl probes skip a missing file and end the plan on a failed one, with `PlanProbeFailed`.
- `requiresPythonOf` returns an error on a failed fetch, so Uv and Pdm end the plan too.
- The apply-time lookups in `Materialize.hs` (`fetchGoModVersion`, `fetchRequiredBdependAtom` and the Sbcl reuse lookup) return the error instead of nothing, so the unit fails with the real cause.
- npm, Bun and Cargo planning already fail on such errors. They get tests, not new rules.

Failed plans are never written to the check cache, so the next run plans again.

Alternative: only change `Left _ -> Nothing` in each place. Rejected: with a plain `Either`, a 404 and a 503 still look the same, and the next planner could repeat the mistake.

### D2. The retry lives in the shared runner

A new `HttpClient` handle replaces the bare manager. It holds the connection manager, the wait and clock functions, and the failure tally (D4). One client is created per run in `app/Main.hs` and passed to the places that build a manager now. The four direct callers move to the runner through D1.

The runner sees the real exception and status, so it can decide exactly:

- **Repeat:** GET or HEAD, with a 5xx status, a connection failure or timeout, a missing or broken response, or a TLS or socket error.
- **Do not repeat:** everything else, including invalid URLs, too many redirects, and all 4xx statuses.

A pure function takes the attempts made and the time since the first one started, and returns the next wait or nothing. It holds the waits 0.5, 1, 2, 4 and 8 s and the 60 s limit. `Retry-After` is ignored; the CDN sent `0` during the outage.

The rate-limit latch stays outside the runner. Its triggers (401, 403, 429) are never repeated. A request that is already retrying when the latch trips counts as in flight.

A request keeps its work slot while it waits, which also limits the load on a struggling host.

Alternatives: retry in each caller, which is what allowed the current gaps; or retry in the manager's settings, which cannot send a request again.

### D3. Cancelling passes through

`tryHttp` rethrows asynchronous exceptions and turns only ordinary ones into text. The wait between attempts is interruptible. Ctrl-C, SIGTERM and `timeout` therefore end a request at any point.

### D4. Error text and the tally

When the attempts run out on a 5xx status, the runner returns an error instead of the response: `HTTP 503 from <url> after 6 attempts`. For a JSON error body it appends the message and rate-limit fields, using the formatting `github-api-resilience` already requires. That formatter moves to `src/Update/Http.hs`. No caller handles a 5xx response in any other way.

Exceptions become one line, for example `no reply within 30 s from <url> after 2 attempts`. URLs are written without their query.

The tally keeps, per host, the number of failed attempts, the last kind of failure, and the URLs that ran out of attempts. At the end of `outdated`, `update` and `rebuild`, a pure function takes the tally and the messages of the failed packages and returns the warnings. A package counts for a host when its message contains one of those URLs. A host without such a URL gets no line.

Example: `raw.githubusercontent.com failed 41 times (last: HTTP 503); 5 packages failed because of it. This is a problem at that host or the connection to it; try again later.`

Alternative: carry a structured cause through every error type. It is more exact, but touches every plan and apply result for one line of output.

### D5. Publishing a release

```
sidecars -> commit or reuse (D6) -> push -> tag check -> create -> upload -> done
                                              |            |         |
                               wrong commit --+     lookup by tag    check asset
                                     |              empty: continue  found: continue
                                     v              else: fail       else: upload once more
                                   fail                                 |
                                                                still failing: clean up
```

- **Tag check:** `GET /repos/{owner}/{repo}/git/ref/tags/{tag}`. 404 means absent. A tag that points straight at the sidecar commit is reused. Anything else, including an annotated tag, fails with a new result that the hold records as stage `create` with a certain remote outcome.
- **Create:** on a 5xx status or no reply, look the release up by its tag. Use it only when its tag and name match the request and it has no assets.
- **Upload:** the request gets its own 5-minute response timeout. After any failure, list the release's assets and compare name, `state`, `size` and `digest`. The SHA-256 is computed only then.
- **Repeat:** only after a 5xx status or no reply. An incomplete asset of the same name is deleted first, because GitHub refuses a second one. Each file is repeated at most once.
- **Cleanup:** delete the release. When that is confirmed and the tag check had found no tag, delete the tag.

The check, lookup and list requests are GETs, so they get the read retries. `latchedHttp` still wraps all of them.

Alternative for a wrong tag: delete and recreate it. Rejected: `assets-publish` forbids changing what existed before the attempt.

### D6. Reusing committed checksums

After writing the sidecars, `goPathsDirty` tells whether they differ from `HEAD`. If they do not, the commit is skipped. A new Git operation returns the last commit that touched those paths, and it becomes the release's target. The push still runs and does nothing when there is nothing to push. The recorded stage names stay the same.

Alternative: treat git's "nothing to commit" as success and use `HEAD`. Rejected: `HEAD` can be a later commit of another package.

### D7. Held record

The release cleanup outcome gains a `tag` field: `deleted`, `kept` or `unconfirmed`. The schema version for package versions goes from 5 to 7, because 6 is the version for prune entries. Prune entries publish nothing and stay at 6. The program does not read held entries, so old ones need no conversion.

## Risks / Trade-offs

- **A long outage still fails packages.** At a 48% failure rate about 1% of files fail after 6 attempts, and about 12% at 70%. → Those packages stay unchanged, and the summary names the host.
- **Failures take longer to appear.** Offline, `outdated` and `update` need about 30 s before the GitHub health check fails, where it was immediate. → Accepted; the limit per request is about a minute.
- **More packages fail visibly.** A failed fetch that was hidden before is now an error. → Intended.
- **Counting packages by URL text can miss one** whose message does not contain the URL, such as a consumer waiting for a failed provider. → The count is only informative.
- **GitHub's behavior after a failed upload is not reproduced here,** only its documented fields. → When the check is unclear, the asset counts as missing and cleanup runs.
- **Many test fakes change** with the fetcher types and the client handle. → Mechanical; the types land before any behavior.

## Migration Plan

No operator action is needed. Two leftover tags exist in the assets repository:

- `dolt-2.9.1` names the right commit. Running `update dev-db/dolt` can finish that release, unless it is published by hand first.
- `filmcraft-0.17.1` names a commit outside `main`. It matters only if that version is published again.

To roll back, revert the commit. Nothing stored on disk depends on the new code.
