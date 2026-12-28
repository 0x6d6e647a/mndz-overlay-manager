# Tasks

Tests use fake HTTP runners and their own temporary directories. No test uses the network or the operator's cache. Run one group's tests with `just test <pattern>`.

## 1. Stop the test leak (D7)

- [x] 1.1 Make `testHypoPlanNotCachedUnderOldBunBin` in `test/Test/Waves.hs` open its check cache in its own temporary directory. Verify that the test passes and that the number of `ov-*` files in `~/.cache/mndz/overlay-manager/check-cache` is the same before and after `just test`. Do not delete the files that are already there.

## 2. Stored files (D4)

- [x] 2.1 Add `src/Update/UpstreamStore.hs` with the default directory from `XDG_CACHE_HOME` and `HOME`, the file layout, and the read and write functions. Verify with tests: a round trip, including bytes that are not UTF-8; both default directories; a path with `/` and with `..` stays one name inside the directory; and a value that is not a full commit is not stored.
- [x] 2.2 Check the digest on reading. Verify with tests that an empty file, a file cut short, a changed byte and a missing first line all count as absent, and that the next write repairs the file.
- [x] 2.3 Give one warning per run for I/O problems and stop writing after a failed write. Verify with tests on a directory that cannot be written and on one that cannot be read: one warning that names the directory and the cause, no exception, and no temporary file left. Also verify that a missing directory gives no warning, and that two threads writing the same file leave one intact file.

## 3. One API request for repository files (D2)

- [x] 3.1 Add the shared function in `src/Update/GitHub.hs` and move `fetchCommittedCargoLock` and `fetchHasRepoFile` onto it. Verify that their existing tests pass, and with new tests: the URL with an encoded path and ref, the media type, the token header with and without a token, a 404, and a rate-limit answer that trips the latch after one request.

## 4. The reader (D1, D3, D5)

- [x] 4.1 Add the reader handle and make `fetchFileAtTag` use it: the results of this run, the store, and the choice of host. Pass it through `src/Update/Go/ModFetch.hs` and `src/Update/Deps/Plan.hs`, and take the store as a required argument in both `productionDepsPlanOps` functions. Verify with tests: with a token only `api.github.com` is requested, without one or with an empty one only `raw.githubusercontent.com`; no switch after a failure; and 200, 404, 502 and a transport error give the same three results as before.
- [x] 4.2 Fill the tag commits from the version listing and request files by commit. Verify with tests: the URL holds the commit at both hosts; a file at an unlisted tag is requested by tag and not stored; and a tag that moves after the listing still gives the listed commit.
- [x] 4.3 Add the operation that passes on the commits of a cached plan, and call it in `src/Update/Check.hs` and `src/Update/Apply/Plan.hs`. Verify with a test: a cached Go plan that needs work, with its `go.mod` stored, is applied without a tag listing and without a file request.
- [x] 4.4 Append the tag to the text of a failed read. Verify with tests for both hosts, and that the failing-host warning still counts the affected packages.
- [x] 4.5 Open the store in `app/Main.hs` for `outdated`, `update` and `rebuild`, with its warning going to the run's log. Verify with planning tests over a fake server, for each ecosystem in `test/Test/FailedFetch.hs`: a second plan with a new handle on the same directory requests only the files that were missing, and gives the same plan.
- [x] 4.6 Verify the remaining scenarios of `upstream-files` with tests: a package that failed halfway requests only the rest; a rate limit ends the command with exit status 1 and keeps the files fetched before; `--refresh` and a check-cache time of zero still use stored files; and `eclean` leaves the directory alone.
- [x] 4.7 Update `README.md`: where files are read from and the number of API calls, next to the token section; the stored files, next to the check cache; what `--refresh` does not do; and the retry section, including what a rerun requests. Verify against the scenarios in the `project-docs` delta.

## 5. Metrics (D6)

- [x] 5.1 Write the `upstream_file` events and both counters. Verify with tests: fetched, missing and failed, each with its fields; one event after several attempts and after two reads of the same file; no event and one `reused` for a stored file; and both counters at `0` when every plan came from the check cache.
- [x] 5.2 Document the event and the counters in the run metrics section of `README.md`. Verify against the scenario of "README documents upstream file metrics".

## 6. Quality gate and real runs

- [x] 6.1 Run `openspec validate cache-upstream-files-by-commit --strict` and `just check`. Both pass, with no change to the stan, weeder or coverage exceptions.
- [x] 6.2 Ask the operator to run a script that asks for the wrap password once and then runs the new build's `outdated --refresh` twice. It should say how long it takes and when it gives up. Verify that no request goes to `raw.githubusercontent.com`, that no package fails with an HTTP error, that the second run has `upstream_files.fetched` at `0`, and that both runs print the same version lines.
- [x] 6.3 Compare the version lines from 6.2 with those of a build without this change, run at about the same time. Verify that they match for every package that the old build could plan. Name the packages that it could not plan because of the CDN.

## Workflow follow-up

- Archive the change, which merges its deltas into `openspec/specs/`.
- Ask the operator whether to delete the leftover `ov-*` files in the check-cache directory.
