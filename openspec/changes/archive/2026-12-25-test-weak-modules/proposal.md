# Proposal

## Why

Eight modules are exempt from the coverage floor because they have few or no tests, and the uv and pdm deps builders are the largest of them. Reading those builders against their specs, and running their parsers on real uv and pdm output, turned up twelve faults. Five of them give a wrong result without any message: a deps archive can hold an unchecked or wrong file, or miss one.

The current archives of the two packages that use these builders are not affected: every packed file that can be compared matches its lock.

## What Changes

**uv packing**

- Every downloaded source distribution is checked against a SHA-256: the hash in the lock for a locked one, the hash from PyPI for a build backend.
- When a lock holds one package at two versions, the version that uv installed is packed, not the first one listed.
- A dependency that uv installs from git, a directory, an archive, a workspace or an editable path is refused, with an error that names it. The git packing code, which never worked, is removed.
- A lock for a project with a dynamic version is accepted, and so are the real forms of git, directory and archive entries.

**pdm packing**

- A distribution that pdm selected is always packed. Today it is dropped when everything else that needs it needs it only on Windows or macOS.
- A locked file is still packed after PyPI yanks it.
- A pre-release is never chosen as a build backend, and backend names match the lock whatever mix of `-`, `_` and `.` they use.
- The spec no longer says that a build backend may be a source distribution. The program never supported that.

**Both**

- Packing stops at the first failed step.

**Tests**

- Tests for seven of the eight exempt modules, and for the uv and pdm paths in planning and materializing. Test data comes from real tool output.
- Free space becomes injectable in every builder. Today 101 of 1934 tests fail when the temp filesystem has 600 MB free.
- uv helpers that only tests use are deleted, and the tests check the builder instead.
- Seven exceptions are removed, and the Overall floors rise to about 85.5% of expressions and 75% of alternatives.

## Non-goals

- Property tests (QuickCheck, Hedgehog, LiquidHaskell). They come next.
- Counting code that runs only in child processes. The `Process.Hangup` exception stays for that reason.
- Changing gate rules, lowering a floor or adding an exception.
- What `just check` does on a clean tree.
- The general reuse and publish paths of materialize.
- Packing uv dependencies from outside a package index.
- Version limits, markers and sdist-only build backends in pdm packing. They are recorded in design.md as known gaps.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `uv-deps-assets`: hashes are verified, packed versions match the installed ones, dependencies from outside a package index are refused, more lock forms are accepted, and a failed step ends packing.
- `pdm-deps-assets`: pdm's selection decides what is packed, yanked locked files still pack, build backends are pure wheels of final releases, and a failed step ends packing.
- `test-coverage`: the required surfaces include the Uv, Pdm and Sbcl builders and the Uv and Pdm plan and materialize paths. The suite does not depend on free disk space, and stand-ins for tool output are captured from the tool.

## Impact

- **Product code**: `Update.Uv.Deps`, `Update.Uv.Lock`, `Update.Uv.Pack`, `Update.Pdm.Deps`, `Update.Pdm.Lock`, `Update.Pdm.Pack` and `Update.Assets.Hash`. The free-space check also touches `Update.DiskSpace`, the Go, Bun, Cargo and Sbcl builders, `Update.Apply.Env`, `Update.Apply.Materialize` and `Update.Spine`.
- **Operators**: `update` can now refuse a uv package that it used to pack wrongly or fail on with an unclear error. `outdated` can plan uv locks that it used to reject. There is no change to the CLI, the configuration, ebuilds or published archives.
- **Tests**: new builder test modules, more tests for the small modules, and `test/fixtures/{uv,pdm,pypi}`. Trimmed captures are in this change's `fixtures/` until then.
- **Gate**: `.config/coverage.floors`.
- **Docs**: `CONTRIBUTING.md`, and `README.md` for the refused uv dependencies.
- **Dependencies**: none.
