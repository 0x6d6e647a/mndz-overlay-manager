# Proposal

## Why

On 2026-12-24 GitHub's file CDN answered many requests with HTTP 503 for over an hour. One failed request was enough to fail a whole package, so 16 packages were not planned.

Two manager bugs made it worse:

- **Wrong plans.** The Go, Sbcl, Uv and Pdm planners treat a file that failed to load as "no requirement" and fall back to an older version. In one run `beads` 1.4.2 got a 503 and 1.0.4 did not, so the plan would have pruned the good 1.4.2 ebuild. The run was interrupted before that happened.
- **Lost uploads.** The `dolt` 2.9.1 upload (377 MB) failed because GitHub did not reply within 30 seconds. The manager deleted the release, and a rerun would probably stop at the assets commit, because the checksums are already committed.

The output also did not show whether GitHub or the manager was at fault.

## What Changes

- **Failed fetches fail the plan.** Only HTTP 404 means a requirement file is missing. Any other failure fails that package with the real error, and nothing is added or pruned for it.
- **Reads are retried.** Every HTTP read the manager makes gets up to 6 attempts over about 15 seconds. No new attempt starts after 60 seconds. HTTP 403, 404 and 429 are final.
- **Ctrl-C stops a retry at once.**
- **Clearer errors.** An HTTP failure is one line with the URL and the number of attempts. `outdated`, `update` and `rebuild` end with one line per host that kept failing.
- **Uploads wait longer.** The manager waits 5 minutes for GitHub's reply to an upload.
- **Failed uploads are checked, then repeated once.** If the asset arrived intact, the release is kept. If not, the file is uploaded one more time before cleanup.
- **A lost reply to "create release" is recovered.** If the empty release exists, publishing continues.
- **Cleanup removes the tag too,** when the failed attempt created it.
- **Reruns work.** Checksums that are already committed are reused. A leftover tag is reused when it names the right commit, and otherwise stops publishing with an error that names it.

## Non-goals

- Reading files through GitHub's API when the CDN fails. Hitting the API rate limit stops the whole command.
- Retrying HTTP 403 or 429, or waiting for a rate limit to reset.
- Retrying downloads made by tools the manager runs, such as `git`, `aria2c`, `cargo` or `go`.
- A `resume` command for held units.
- Deleting leftover tags from earlier runs. The operator does that.

## Capabilities

### New Capabilities

- `http-request-resilience`: which HTTP requests are retried and for how long, and how request failures and failing hosts are reported.

### Modified Capabilities

- `runtime-lanes`: a requirement file that cannot be fetched fails the package's plan, for every ecosystem.
- `go-tree-lanes`: a `go.mod` that cannot be fetched is not a missing one.
- `sbcl-deps-assets`: the same for `sbcl.version`.
- `pdm-deps-assets`: the same for `pyproject.toml`.
- `assets-publish`: upload wait, check and repeat, recovery of release creation, tag cleanup, leftover tags, and reuse of committed checksums.
- `held-units`: a `publish` hold records what happened to the release's tag.
- `project-docs`: the README documents retries, the outage line, and recovery from a failed publication.

## Impact

- **HTTP code:** `src/Update/Http.hs`, and every place that builds its own HTTP manager: `src/Update/GentooTree.hs`, `src/Update/Check.hs`, `src/Update/Go/ModFetch.hs`, `src/Update/GitHubHealth.hs`, `src/Update/Spine.hs`, `src/Update/Assets/Release.hs`, `src/Update/Deps/Plan.hs` and `app/Main.hs`.
- **Planning code:** `src/Update/Deps/Plan.hs`, `src/Update/Go/Plan.hs`, `src/Update/Go/ModFetch.hs`, `src/Update/Cargo/Msrv.hs` and `src/Update/Apply/Materialize.hs`.
- **Publishing code:** `src/Update/Assets/Release.hs`, `src/Update/Apply/Materialize.hs`, `src/Update/Git.hs` and `src/Update/Held.hs`.
- **`held.json`:** a new schema version for package versions, with one added field.
- **GitHub API:** one extra request per published release for the tag check. The other new requests happen only after a failure. The existing token permission (Contents: write) covers them.
- **Slower failures:** when a host is down or the machine is offline, commands take longer to report it.
- No new dependencies, options or config keys.
