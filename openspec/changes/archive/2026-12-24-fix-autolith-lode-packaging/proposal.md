# Proposal

## Why

`update` run `20261223T191314-0800-3563889.812f` held `dev-util/autolith` 0.79.0 on its native `~amd64` gate with `Active manifest records dirty source`. Autolith 0.79.0 moved its LSP, debugger, structural-editing and Emacs code from `src/` into a new top-level `lodes/` directory, and records those files as image inputs. The ebuild commits a fixed list of paths to its fabricated Git repository, and `lodes` is not on it. The same list broke when upstream added `client/`.

Committing `lodes/` gets 0.79.0 installed, but exposes a second defect that no smoke check covers: no lode activates from the installed package. The installed files differ from the build tree in path and timestamp, so ASDF tries to reload systems that are already in the image, and fails. Lodes that users write fail the same way. In 0.78.0 the LSP and Emacs tools were built in, so 0.79.0 would silently lose them.

## What Changes

- Overlay revision `dev-util/autolith-0.78.0-r1`, which becomes the template `update` copies for 0.79.0 or newer:
  - The source payload is everything left after the ebuild's removal list, not a fixed list of paths. `Formula/`, `justfile` and `release/` join the removal list. A new upstream directory then ships without an ebuild change.
  - `lodes/` ships whole, including its test files, because upstream hashes them as image inputs.
  - The build stops after the active core is built if the source tree has changed or untracked files, and names them.
  - When an image relocates to the installed share, the systems it already contains are marked immutable, so lodes activate without reloading them.
  - An upgrade from below 0.79.0 prints how to declare the packaged lodes and suggests the optional Emacs packages. No USE flags are added.
  - The post-install probe of the active core runs. Its guard compared `ROOT` with `/`, which is never true from EAPI 7 on, so the probe has never run.
  - The license inventory comment records that `daphne` and `sbcl-workers` ship COLL text. The `LICENSE` tokens do not change.
- The shared `files/installed-check` gains a `lodes` mode that activates every packaged lode and a small user-written one.
- The manager's autolith smoke definition gains a `lodes` check that runs that mode.
- `update autolith` then regenerates and publishes 0.79.0 or newer and prunes the donor revision.

## Non-goals

- Fixing lodes that users write for 0.78.0. They fail there for a different reason, a leftover path into the deleted build directory, and `update` prunes that version.
- Revising `0.71.1-r3`. It has no lodes and keeps its ebuild, including the post-install guard that never passes.
- Packaging `ast-grep`, which the structural lode needs at run time.
- The `luciusmagn/autolith` → `lambda-symbolics/autolith` rename. The GitHub redirect still works.
- Changes to update planning, template selection, the CLI, or the smoke time limits.
- Resuming the held 0.79.0 entry. Its patch carries the old template.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `dev-util-autolith-seed`: the share holds everything the release ships except the named packaging and compile-only files, with `lodes/` whole. New requirements cover the source tree staying clean during image builds, lodes activating from the installed package, the upgrade message, and the post-install probe.
- `smoke-checks`: the autolith definition gains an offline check that lodes activate.

## Impact

- **mndz-overlay** (separate repository, signed commits): the `0.78.0-r1` ebuild, `files/installed-check` and package metadata, then the version and prune commits that `update` makes.
- **mndz-overlay-manager**: the autolith entry in `src/Smoke/Definitions.hs`, its tests in `test/Test/SmokeDefinitions.hs`, and the two specs. README, CONTRIBUTING and AGENTS do not describe this package's checks and do not change.
- **mndz-overlay-assets**: `update` publishes the dependency archive of the version it selects.
- **Order**: implementation starts after `smoke-language-flags-off` is committed, because both changes use the same two working trees. Within this change, the overlay script is committed before the manager check that calls it.
