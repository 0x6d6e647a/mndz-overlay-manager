# Proposal

## Why

Several modules under `Update.Go` hold code that every `DepsAndAssets` ecosystem uses. The npm code compares Node versions with `compareGoVersions`, a Python slot is stored in a field called `ltGoReq`, and the md5-cache code imports a Go planning module to ask whether a version is `9999`. A reader has to know that "Go" often means nothing there.

`runtime-naming-cleanup` did the first half in July: it renamed the plan type and moved the ceilings. The rest waited for `remove-unused-go-planner`, `run-apply-tests-on-real-planning` and `limit-test-only-code`, which deleted much of the code that would otherwise have been renamed. All three are archived and committed.

## What Changes

- Move all shared code out of `Update.Go`, so that only code for Go packages stays there. `Update.Go.Lanes` becomes `Update.Runtime.Lanes`. `Update.Go.Plan` disappears, and its parts go to the modules that they belong to.
- Rename the shared fields and functions that still say "Go", and the field prefix `glp`, which stands for a type name that no longer exists.
- Remove two private copies of version helpers that sit next to the moved originals.
- Rename the stored counterpart of `ltGoReq` in the check cache as well, and raise the version of the cache file from 2 to 3. The first `outdated`, `update` or `rebuild` with the new program logs one warning, ignores the old file and checks its packages live. With the default lifetime of five minutes, the old results would rarely have been used anyway.
- Correct the `check-cache` requirement that states the version of the file as `1`. The program has written 2 since `560eef4`. The new text names no number and says what happens to a file with another version.

Apart from the ignored cache file, nothing changes: plans, messages, exit statuses and requests stay the same.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `check-cache`: the requirement on the content of the file no longer names a version number and gets a new title. A new requirement says that a file with another schema version is not used.

## Impact

- **Code:** `src/Update/Go/` (`Lanes`, `Plan`, `Vendor`, `Version`), the new `Update.Runtime.Lanes` and `Update.Runtime.Version`, `Overlay.Version`, `Update.EbuildSelection`, `Update.Deps.Plan`, `Update.GitHub`, `Update.CheckCache`, and the imports of every module that uses the moved code. The `.cabal` file lists the new modules.
- **Tests:** imports and names in the modules that use the moved code. `test/Test/CheckCache.hs` also gets the tests for the new cache version.
- **Documentation:** one comment in `.config/stan.toml`. `README.md`, `CONTRIBUTING.md` and `AGENTS.md` mention neither the modules nor the cache version, so they stay.
- **Operator:** going back to an older build ignores the cache file once more, with the same warning.

## Non-goals

- Any change to how versions, lanes or ceilings are chosen.
- Splitting `Update.Runtime.Lanes` or `Update.Deps.Plan` into smaller modules.
- Merging `isLiveRuntimeVersion` with `isLivePackageVersion`. They differ: the first also counts `99999999` as live.
- Archived changes, the recorded data of commit `957d533` in the tests, and documents outside this repository. They keep the old names.
