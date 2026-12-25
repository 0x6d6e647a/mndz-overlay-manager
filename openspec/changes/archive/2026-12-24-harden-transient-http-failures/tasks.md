# Tasks

Tests use fake HTTP runners, waits and clocks. No test waits in real time or uses the network. Run one group's tests with `just test <pattern>`.

## 1. Failed fetches fail the plan (D1)

- [x] 1.1 Add the three-way file result and one function that fetches a file at a tag. Use them for the Cargo, `rust-toolchain.toml`, `uv.lock`, `pdm.lock`, `pyproject.toml`, `go.mod`, `sbcl.version` and Bun `package.json` fetchers, and update the test fakes. Verify with a test of the function (200, 404, 503 and a transport error) and with the existing planner tests, whose expected plans do not change.
- [x] 1.2 End the plan on a failed `go.mod` fetch, in both `src/Update/Go/Plan.hs` and `planGo` in `src/Update/Deps/Plan.hs`. Verify with a test for each: the newest version fails with 503 and an older one loads, the plan fails with the URL in the message, and no older `go.mod` is requested. Also test that a 404 still moves on to the older version.
- [x] 1.3 End the plan on a failed `sbcl.version` fetch, and make `requiresPythonOf` return the error for Uv and Pdm. Verify with a planning test for each ecosystem, including a `cmake-language-server` case where `pdm.lock` loads and `pyproject.toml` gets a 503. The message must not be "no candidate satisfies any runtime ceiling".
- [x] 1.4 Verify that npm, Bun and Cargo planning also fail on a 503, with one test each. Fix any that does not.
- [x] 1.5 Return the fetch error from the apply-time lookups in `src/Update/Apply/Materialize.hs` (Go, npm, Bun and Sbcl). Verify with a reuse-path test that the unit's error names the URL.
- [x] 1.6 Verify with an `update` test on a fake overlay with `beads` 1.0.4 and 1.4.2, where the `go.mod` of 1.4.2 gets a 503: the package fails, both ebuilds and the Manifest are unchanged, another selected package is still updated, and the check cache has no entry for `beads`.

## 2. Retries in the shared runner (D2, D3)

- [x] 2.1 Make `tryHttp` rethrow asynchronous exceptions. Verify with a test that cancels a thread inside a request and sees it end, and with a test that an ordinary exception still becomes text.
- [x] 2.2 Add the pure retry policy: the waits, the 6 attempts and the 60-second limit. Verify with a table test, including attempts that each take 30 seconds (2 attempts) and a first attempt that takes longer than 60 seconds (1 attempt).
- [x] 2.3 Add the `HttpClient` handle and the retry loop in `src/Update/Http.hs`. Verify with tests: 503 twice and then 200; 503 six times; each repeated kind of exception; no repeat for 401, 403, 404, 429 or an invalid URL; no repeat for POST and DELETE; HEAD is repeated; a body that breaks off is requested again; and a cancel during a wait makes no further attempt.
- [x] 2.4 Create one client per run in `app/Main.hs` and pass it to every place that called `newMetricsManager`. Verify that `grep -rn "newManager\|httpLbs " src app` finds direct use only in `src/Update/Http.hs` and in the separate token-setup client of `src/Update/GitHubToken.hs`, which must use the same runner, and that the metrics tests still see one `http` span per attempt.
- [x] 2.5 Verify with a test that a 403 rate-limit answer still trips the latch after one request, and that a 5xx from `api.github.com` does not trip it.

## 3. Error text and failing hosts (D4)

- [x] 3.1 Write HTTP failures as one line with the URL, without its query, and the number of attempts. Keep GitHub's message and rate-limit fields for `api.github.com`. Verify with tests for a 5xx, a timeout, a connection failure and an upload, and that no header or token appears in the text.
- [x] 3.2 Add the tally and the pure function that makes the host warnings. Verify with tests: several packages for one host, two hosts, a host that recovered (no line), an unrelated package failure (not counted), and no failures (no output).
- [x] 3.3 Log the warnings after the package results in `outdated`, `update` and `rebuild`. Verify with CLI-level tests that standard output and the exit status are the same with and without the warning.
- [x] 3.4 Document retries, the waiting time, the statuses that are not retried, the warning, and that affected packages stay unchanged, next to the GitHub health check in `README.md`. Verify against the scenario of "README documents request retries and failing hosts".

## 4. Publishing that recovers (D5, D6, D7)

- [x] 4.1 Give the asset upload a 5-minute response timeout. Verify with a test that the upload request carries it and that other requests keep the default.
- [x] 4.2 Check the release's assets after a failed upload, and repeat the upload once. Verify with fake-HTTP tests: a lost reply with a matching asset; a wrong size, a wrong digest, a missing digest and an unfinished asset; a 502 followed by success; two failures (no third upload); a 422 (no repeat); an incomplete asset deleted before the repeat; and a second file failing after the first succeeded.
- [x] 4.3 Look the release up after an unclear creation failure. Verify with tests: an empty release with the requested tag and name is used; none found; one with assets or another name; a 422 without a lookup; and exactly one creation request in every case.
- [x] 4.4 Check the tag before creating the release, and add the result for a tag that names another commit. Verify with tests: absent, right commit, wrong commit, annotated tag, and a failed check. The last three create nothing, and the wrong-commit error names the repository, the tag and both commits.
- [x] 4.5 Delete the tag after a confirmed release deletion when this attempt created it. Verify with tests: created by the attempt, existed before, release deletion unconfirmed, and tag deletion failed.
- [x] 4.6 Add the tag outcome to `src/Update/Held.hs` and raise the schema version for package versions to 7. Verify with held-entry tests for `deleted`, `kept` and `unconfirmed`, for a wrong leftover tag (stage `create`, not uncertain), and that a prune entry stays at version 6.
- [x] 4.7 Reuse the committed sidecars. Add the Git operation that returns the last commit that touched given paths. Verify with tests on a real temporary repository: unchanged sidecars make no commit and give the earlier commit, even when a later commit of another package is `HEAD`; changed sidecars are committed.
- [x] 4.8 Verify the whole sequence with an apply test: the first run commits, pushes and fails both uploads; the second run builds the same tarball, makes no assets commit, creates the release on the earlier commit and commits the overlay.
- [x] 4.9 Update "Held units" in `README.md`: the check, the repeat, the cleanup, rerunning `update`, deleting a leftover tag, and `held.json` version 7. Verify against the scenarios of "README documents recovery from a failed publication".

## 5. Quality gate and real runs

- [x] 5.1 Run `openspec validate harden-transient-http-failures` and `just check`. Both pass, with no change to the stan or weeder configuration.
- [x] 5.2 Run the built binary's `outdated --refresh` on the real overlay (read-only). Verify that its version lines match those of a build without this change, run directly before or after it, and that no host warning appears when no request failed.
- [x] 5.3 Ask the operator to run `update dev-db/dolt` in their terminal. If `dolt-2.9.1` is still unpublished and 2.9.1 is still the newest version, verify that the release is created on the existing tag at `1d00f46`, without a new assets commit if the tarball is identical. If it has been published or replaced by then, record that here and rely on 4.8.

## Workflow follow-up

- Archive the change, which merges its deltas into `openspec/specs/`.
