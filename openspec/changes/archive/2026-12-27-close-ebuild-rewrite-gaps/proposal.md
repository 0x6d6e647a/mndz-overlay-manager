# Proposal

## Why

The change `property-test-parsers` made ebuild rewrites precise, but it left two things behind. Four error messages in each published `dev-util/autolith` ebuild still carry an SBCL version that an old rewrite put there, and two of them are installed. Several smaller rewrites and readers in the manager still work on the whole text of an ebuild, so they can change comments and messages, or miss a real value.

Upstream has released Autolith 0.81.0. `update` copies the newest local ebuild, so the messages need repair first. That release also stops recording a file that the package's install check demands, so without a fix the update fails.

## What Changes

**Autolith in the overlay**

- New revisions of both ebuilds, `0.71.1-r4` and `0.79.1-r1`, whose messages name no fixed SBCL version. When the SBCL version does not match, the installed adapter says to re-emerge `dev-util/autolith` or to unset `AUTOLITH_SBCL`, instead of telling the reader to install SBCL.
- The shared install check requires a recovery input only when the packaged release records it.
- After both are published, `update autolith` brings in 0.81.0.

**Rewrites in the manager**

- Raising the Dolt floor of Gas Town changes only real `dev-db/dolt` atoms. A missing atom stays an error.
- An upper bound on a runtime package, such as `<dev-lang/go-1.27`, is refused like a blocker. Today it silently becomes a second lower bound.
- Moving an ebuild to another Python slot changes the `PYTHON_COMPAT` array, the dependency atoms, and interpreter paths outside of comments. A `PYTHON_COMPAT` that cannot be set to one slot is refused.
- Setting the source tag of a Uv or Pdm ebuild changes `SRC_URI`, not the first matching text in the file.
- Bun commands and the compile directory are found in the real phase functions. A comment that names a phase no longer hides them.

**Readers in the manager**

- The check for outdated Uv and Pdm ebuilds, and the smoke planner, read the Python slot from the array and the tag from `SRC_URI`, not from comments.
- A Gentoo runtime ebuild that is not valid UTF-8 or cannot be opened is skipped with a warning. Today it stops the run.
- A Bun version with four parts, such as `1.2.3.4`, is not a version.

**Quality gate**

- `just check` runs or reuses the build, coverage, stan and weeder on a clean tree. Today it skips them and passes.

## Non-goals

- `GIT_CRATES` arrays and the cargo hook lines in `src_prepare`.
- Rewrites of asset URLs, which still work on the whole text. They are recorded in the design as a known gap.
- General tests for `Update.Apply.Materialize`. That is the next change.
- Hedgehog, state machines and LiquidHaskell.
- Telling an interpreter path in a quoted message from one in a command.
- Rewording the comments of `cmake-language-server` that name an interpreter path.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `dev-util-autolith-seed`: messages name no fixed SBCL version, advice for a version mismatch, recovery inputs that depend on the release, and SBCL checksum files that depend on the release.
- `ebuild-assignments`: upper bounds are refused, array elements and phase functions are read without comments, and the exception for interpreter paths.
- `gastown-dep-gates`: the Dolt floor changes only dependency atoms, and a missing atom is an error.
- `uv-deps-assets`: where the source tag and the Python slot are written, and when that is refused.
- `pdm-deps-assets`: the same as for Uv.
- `bun-deps-assets`: which functions count as the compile and test phases.
- `runtime-lanes`: Gentoo ebuilds that cannot be read as a file.
- `git-hooks-quality-gates`: the full pipeline on a clean tree.

## Impact

- **Overlay**: `dev-util/autolith` only. Every commit and push there waits for the operator's confirmation.
- **Product code**: `Update.EbuildText` also reports comments, function bodies and the place of arrays. `Update.DependText`, `Update.EbuildEdit`, `Update.Gastown.Gates`, `Update.Adequacy`, `Update.Runtime.Ceilings`, `Update.OverlayTree`, `Update.Bun.Cache`, `Update.Apply.OverlayWrite`, `Update.Apply.Materialize`, `Smoke.Floors` and `Smoke.Plan` use it or lose their own rules. A prototype adds 179 lines and removes 228.
- **Operators**: `update` can refuse an ebuild with an upper bound or an unusual `PYTHON_COMPAT`. `outdated` and `update` warn about an unreadable Gentoo file instead of stopping. There is no change to the CLI or the configuration.
- **Contributors**: `just check` and `hk check` take as long as a full gate on a clean tree whose results are not recorded yet, and well under a second otherwise. A commit with nothing staged, such as a reworded message, runs or reuses the four steps too.
- **Docs**: `README.md` for the refusals and the warning, `CONTRIBUTING.md` for the clean tree.
- **Dependencies**: none.
