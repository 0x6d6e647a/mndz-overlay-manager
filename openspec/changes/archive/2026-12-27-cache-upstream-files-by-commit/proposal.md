# Proposal

## Why

Since 2026-12-24 the GitHub CDN location nearest the operator refuses most requests to `raw.githubusercontent.com` for files it has not cached. On 2026-12-26 71% of attempts failed. A full `outdated` lost 16 of 49 packages after all retries, while `api.github.com` answered normally.

The manager also asks for far more than it needs. A full run reads about 550 small files, and 92% of the downloads since 2026-12-07 were files that an earlier run had already read. A file at a commit never changes, but the manager forgets it when the plan expires after 5 minutes, so a later rerun starts over and loses other files.

## What Changes

- **Files are read from GitHub's API when a token is available.** Without a token they still come from `raw.githubusercontent.com`.
- **Files are requested by commit, not by tag.** A tag that moves during a run cannot mix two sources.
- **Fetched files are kept permanently,** in the manager's cache directory, by repository, commit and path. A later run reads them from disk. `--refresh` and `check-cache-ttl` do not affect them.
- **"Not found" is not remembered.** GitHub gives the same answer for a missing file and a missing repository.
- **A damaged stored file is fetched again.** If the store cannot be read or written, the run logs one warning and continues.
- **A failed read names the tag,** because the API's URL does not show the version.
- **Run metrics show the reads:** totals for reused and fetched files, and one event for each file that was requested.
- **A test stops writing into the operator's real check cache.** It has left about 11,770 files there.

This reverses one non-goal of `harden-transient-http-failures`, which left out API reads because a rate limit ends the whole command. Keeping the files makes that affordable: the first run needs about 650 of the 5,000 hourly calls, and later runs about 100 to 160 on most days.

## Non-goals

- Switching between the two hosts when one fails.
- Fetching several files in one request, for example with GraphQL or source archives.
- Keeping other answers tied to a commit: commit dates, and the `Cargo.lock` and `craft-i18n.rev` checks of `update`.
- Removing old stored files, or a setting that turns the store off.
- Deleting the check-cache files the test has already left behind. The operator decides that separately.
- Changing the retry rule.

## Capabilities

### New Capabilities

- `upstream-files`: where the files that state a package's runtime requirements are read from, and how fetched files are kept and reused.

### Modified Capabilities

- `http-request-resilience`: the message for a failed read of an upstream file names the tag.
- `run-metrics`: a new event for each requested upstream file, and totals for reused and fetched files.
- `project-docs`: the README documents where upstream files are read from, the stored files, and the new metrics.

## Impact

- **Reading code:** `src/Update/UpstreamFile.hs`, `src/Update/Deps/Plan.hs`, `src/Update/Go/ModFetch.hs` and `src/Update/GitHub.hs`, plus one new module for the stored files.
- **Cached plans:** `src/Update/Check.hs` and `src/Update/Apply/Plan.hs` pass on the tag commits that a cached plan holds.
- **Wiring:** `app/Main.hs` opens the store for `outdated`, `update` and `rebuild`.
- **Tests:** the fetch tests in `test/Test/FailedFetch.hs`, `test/Test/Policy.hs` and `test/Test/CaddyAnalyzer.hs`, and the leaking test in `test/Test/Waves.hs`.
- **GitHub API quota:** more calls on the first run and when new versions appear. If file reads hit the rate limit, the command ends with exit status 1, as for tag lookups.
- **Disk:** about 100 MB a year at the current rate.
- No new dependencies, options or config keys. The check cache format does not change.
