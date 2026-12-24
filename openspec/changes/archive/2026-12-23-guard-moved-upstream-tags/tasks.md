# Tasks

## 1. Tag commits and release lookup (D1, D2)

- [x] 1.1 Keep each tag's commit in `src/Update/GitHub.hs` listings and pass it through `dpoListVersions`, `poListVersions` and the Uv/Pdm raw-tag path. Verify with HTTP-fake tests: commits survive pagination and prefix stripping, and npm versions have none.
- [x] 1.2 Add the release lookup and the commit-date lookup as injectable operations. Verify with HTTP-fake tests: full release, prerelease, 404, HTTP 500, and HTTP 403 tripping the latch.
- [x] 1.3 Call the lookup from the shared, Go and Uv/Pdm walks for versions newer than every local one. Verify with planning tests for each walk: an unreleased newest version is skipped for the next one; a local version is never looked up; no lookup happens when nothing is newer; one lookup when the newest fills every lane; a lookup error fails the package.
- [x] 1.4 Add skipped versions and tag commits to `RuntimeLanePlan`. Verify that the plans in the tests from 1.3 carry them.

## 2. Commit line and archive check (D4, D5, D8)

- [x] 2.1 Add the commit-line helper and tag-archive URL expansion to `src/Update/EbuildEdit.hs`. Verify with tests: insert, replace, no duplicate, no tag archive, and URLs using `${PN}` (codex) and a literal tag (Uv).
- [x] 2.2 Add a reader for the commit in a GitHub tag archive, with `zlib` as a direct dependency. Verify with small fixture archives: valid, no comment, truncated, not gzip. Also read opencode's cached archive and get `adc701182843aa571988547015c31c3117d3b82f`.
- [x] 2.3 Write the commit line in the overlay write step, and check the archive around `ebuild … manifest`. Verify with apply tests using a fake ebuild runner: a stale cached archive is replaced; a mismatch fails before the gate and names both commits; a crates.io package gets no line.
- [x] 2.4 Fail a content fix whose tag has moved or is missing before any write. Verify with an apply test that the message names `rebuild` and the overlay is unchanged.

## 3. Reporting (D3)

- [x] 3.1 Add the pure findings function. Verify with a table test: 23 hours 59 minutes, 24 hours 1 minute, unknown date, moved, missing, matching, and no commit line.
- [x] 3.2 Store the new plan field in the check cache, and treat a GitHub deps entry without it as a miss. Verify with cache tests: round trip, old entry, and a cached skip that passes 24 hours.
- [x] 3.3 Log the findings in `outdated` and `update`. Verify with tests that each is logged once, on live and cached runs, that the exit status is unchanged, and that a moved package with a newer version is still updated.
- [x] 3.4 Write `upstream_tag` events and the two `run_end` counters. Verify with recorder tests: an info-level finding is recorded at the default log level, a moved tag has both commits, and both counters are 0 when nothing is found.
- [x] 3.5 Explain the messages in the README `outdated` and `update` sections, and the event and counters under "Run metrics". Verify against the `project-docs` scenarios.
- [x] 3.6 Report a skipped tag at info level when its commit is older than the newest local version's. Verify with tests for older, newer, equal and unknown dates, one local date lookup per package, and the cache round trip. On the real overlay, `badger` and `dolt` no longer warn.

## 4. Assets revision (D6)

- [x] 4.1 Add reading, writing and removing `ASSETS_REV` to `src/Update/EbuildEdit.hs`, including `${P}` uses in unpack steps. Verify with tests on copies of the seven ebuilds that name their tarball in `src_unpack`, on one crates and one vendor ebuild, and with a malformed value.
- [x] 4.2 Pass the asset version through classification, reuse lookup, adequacy, staging, sidecars and publication. Verify with tests: a `-r2` content fix reuses release `…-r1`; a new PV drops the variable; packages without it keep their current names, with the existing tests unchanged.

## 5. The `rebuild` command (D5, D7)

- [x] 5.1 Add the `rebuild` parser, its help and top-level help entry, metrics recording and command name. Verify with CLI tests: no package is a usage error, `--exclude` is rejected, `--no-compile-cache` is accepted, and the help covers the spec's points.
- [x] 5.2 Add the helper to `src/Update/Manifest/Dist.hs` that removes named `DIST` records. Verify with tests that other records and lines are unchanged.
- [x] 5.3 Add the rebuild planning mode. Verify with planning tests: only moved versions are chosen; all versions when none moved; a newer upstream version is ignored; no pruning; a version without a lane fails; a moved tag without a full release fails; a missing tag fails.
- [x] 5.4 Wire the command through the spine in `app/Main.hs` and `src/Update/Spine.hs`. Verify with a spine test using fakes: `foo-1.0` becomes `foo-1.0-r1`, assets are published as `foo-1.0-r1` before the overlay push, the old release is untouched, the source archive's record is replaced, and the commit comparison is logged as a warning. Also test a taken release name, a failing gate, and a selection containing a package without assets.
- [x] 5.5 Add the README `rebuild` section and mention the command where the README lists work commands. Verify against the `project-docs` scenarios and `rebuild --help`.

## 6. Quality gate

- [x] 6.1 Run `openspec validate guard-moved-upstream-tags` and `just check`. Both pass, with no change to the stan or weeder configuration.
- [x] 6.2 Run the built binary's `outdated --refresh` on the real overlay (read-only). It finishes normally, and its version lines match the previous build's except for versions skipped for lack of a release.

## 7. Overlay backfill

Do not run `eclean` before 7.1 is done. Use the new build from here on.

- [x] 7.1 Collect the commit for each of the 32 ebuilds. Read it from the cached archive; for the 7 that are not cached, download the archive to a temporary directory. Verify that every archive matches its Manifest SHA512 before its commit is used, and that every commit except opencode's equals the upstream tag.
- [x] 7.2 Add the commit lines to the overlay ebuilds, with opencode 2.6.7 at `adc701182843aa571988547015c31c3117d3b82f`. Verify that `git diff` shows only 32 added comment lines, with nothing staged.
- [x] 7.3 Ask the operator to run `gencache --force` for the 28 packages in their terminal, then commit (signed) and push the ebuilds. Verify that the overlay is clean, and that only `_md5_` changed in the cache entries.

## 8. Repair opencode

- [x] 8.1 Run `outdated --refresh opencode`. Verify that it warns that `v2.6.7` moved from `adc7011…` to `e78283a…` and names `rebuild dev-util/opencode`, and that a second run repeats the warning from the cache. If upstream has released a newer version, the warning must still appear.
- [x] 8.2 Ask the operator to run `rebuild opencode` in their terminal. Verify that `opencode-2.6.7-r1` is pushed with commit `e78283a2217c8c7501c5b45a4687ab1781f8e8c2` and `ASSETS_REV="-r1"`, that both smoke types passed, and that release `opencode-2.6.7` still exists. If the tag has moved again, expect its new commit. If a newer version has already replaced 2.6.7, ask the operator which package to use for this test.
- [x] 8.3 Ask the operator to emerge opencode on their system. Verify that it installs and `opencode --version` reports 2.6.7, and that `outdated --refresh opencode` no longer warns.

## Workflow follow-up

- Archive the change, which merges its deltas into `openspec/specs/`.
- Refresh the `run-metrics` delta of `fix-concurrent-run-sweep`, which modifies the same event list.
- Revise `install-ralph-tui-runtime` to use `rebuild ralph-tui` instead of deleting and recreating its release.
