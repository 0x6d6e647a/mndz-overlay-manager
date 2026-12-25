# Tasks

Tests use in-memory fetchers and fake HTTP runners. No test uses the network. Run one group's tests with `just test <pattern>`.

## 1. Cargo target tables (D1)

- [x] 1.1 In `src/Update/Cargo/Msrv.hs`, record an undecidable table only for an enabled dependency with a local path, directly or through the workspace document. Verify with floor tests in `test/Test/Lanes.hs` for every scenario of "Undecidable target tables count only for local crates", including mise's `mimalloc` table, and check that the existing `weirdness`, `nvptx64` and `target_vendor = "unknown"` cases stay incomplete.
- [x] 1.2 Reword the reasons for undecidable conditions and target names so that they name the condition and the manifest. Verify in the same tests, for `cfg(...)` and for a bare target name.
- [x] 1.3 Raise `cargoFloorPolicyVersion` to `"4"`. Verify with a check-cache test that a Cargo entry with policy version 3 is a miss.
- [x] 1.4 Verify with a harvest test that a cloned tree with mise's table gives its floor instead of the "incomplete clone" error.

## 2. Requirement readers (D2)

- [x] 2.1 Add `src/Update/Requirement.hs` and list it in `mndz-overlay-manager.cabal`. Return a requirement or a reason from the Go, Cargo, Sbcl, Uv and Pdm readers. Verify with a test per ecosystem for each "Unreadable" case in the table of D2 that checks the reason text, and with the existing tests that a 503 still fails.
- [x] 2.2 Give the Npm fetcher its three cases and remove `isNpmEnginesOmitted`. Verify with tests: a parseable range, an omitted field with and without a donor atom, `*`, malformed JSON, and a 503.
- [x] 2.3 Do the same for Bun, where a missing `package.json` is unreadable. Verify with tests: no minimum, a 404, a 503, and that an unreadable result is not requested twice in one run.
- [x] 2.4 Turn an unreadable requirement into an error in the readers of `src/Update/Apply/Materialize.hs`. Verify with tests for Npm and Bun that the version being built fails and its error shows the reason.

## 3. Skip or fail while planning (D3, D4)

- [x] 3.1 Collect unreadable versions in all three walks, store them in the plan for every source, and call the new hook, also when planning then fails. Verify by adding cases to the `walks` table in `test/Test/UpstreamTag.hs`: newest unreadable, several unreadable, one between two lanes, and all unreadable. Change the Npm and Bun planning tests that expect a failure for a newer version.
- [x] 3.2 Fail the plan when the walk reaches an unreadable local version. Verify for each walk: the error names the version and the reason, older versions are not requested, and a local version that newer ones make unnecessary is neither read nor a failure.
- [x] 3.3 Exempt `rebuild`. Verify with a test that rebuilds two versions, one of them unreadable: that one fails with the current message, the other is rebuilt, and no skip warning is logged.
- [x] 3.4 Verify with an `update` test on a fake overlay with 1.3 and 1.2, where the requirement of 1.3 cannot be read: the package fails, both ebuilds and the Manifest are unchanged, another selected package is still updated, and the check cache has no entry for the failed one.

## 4. Check cache (D4)

- [x] 4.1 Store and load `unreadable_versions`, and treat an entry without the field as a miss. Verify with tests in `test/Test/CheckCache.hs`: a round trip with none and with two versions, and an old entry of a Go, an Npm and a Cargo package.
- [x] 4.2 Report from a cached plan through the same hook, in `outdated` and in `update`. Verify with a test that runs `outdated` twice: the second run logs the same warning, reads no requirement file, and records `from_cache` as true.

## 5. Warning, metrics and README (D5)

- [x] 5.1 Rename `Update.TagReport` to `Update.PlanReport`, collect unreadable versions there, and report them from `app/Main.hs` and `src/Update/Spine.hs`. Verify with tests: one version, 27 versions (one warning and 26 info messages), a package planned twice, a live plan over a cached one, and a plan that fails after a skip. The existing tag tests still pass.
- [x] 5.2 Verify with a CLI-level test that `outdated` prints the same standard output and exits with `0` with and without a skipped version.
- [x] 5.3 Record the `unreadable_version` events and the `unreadable_versions` counter. Verify with tests: 27 events at the default log level, and a counter of `0` when nothing was skipped.
- [x] 5.4 Document the warning, `-v`, and the failure for an overlay version in the `outdated` section of `README.md`, and the event and counter in the metrics section. Verify against both scenarios of "README documents unreadable versions".

## 6. Quality gate and real runs

- [x] 6.1 Run `openspec validate report-unreadable-versions` and `just check`. Both pass, with no change to the stan or weeder configuration.
- [x] 6.2 Ask the operator to run `just run -- outdated --refresh` in their terminal, once with this change and once without it. Verify that mise is offered 2026.12.17 or newer, that no other version line differs, and that every new warning names a version that really has the stated problem. If mise has moved on by then, compare against its `Cargo.toml` files and record that here.
  - Done 2026-12-24 by the operator, over the whole overlay. Without the change (`fe0f123`), mise is offered 2026.12.16; with it, 2026.12.17. No other version line differs. There is no new warning: the plans of all 38 packages with dependency plans list no unreadable version. Upstream's `Cargo.toml` for 2026.12.17 has `rust-version = "1.97"`, as planned, and its `musl` table holds only `mimalloc`.
  - `raw.githubusercontent.com` failed about half of the requests, so the compared runs left out `--refresh` and reused the check cache for the packages that had already succeeded. The run with the change planned all 38 live, because it does not accept plans without the list of unreadable versions. Both runs used the same Gentoo tree commit. The plans without the change came from `--refresh` runs of the same evening; the one for codex came from a build just before `fe0f123`.

## Workflow follow-up

- Update mise with `just run -- update mise`. This publishes assets and pushes commits, so it is the operator's choice.
- Archive the change, which merges its deltas into `openspec/specs/`.
