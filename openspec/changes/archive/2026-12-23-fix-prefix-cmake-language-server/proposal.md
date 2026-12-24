# Proposal

## Why

`dev-util/cmake-language-server` 0.1.11 does not build in a Gentoo Prefix: the ebuild names the host's `/usr` for pdm, for Python and for the installed virtualenv. `update` does not show this, because 0.1.11 is still upstream's latest release and no bump triggers the smoke gate. The next bump would fail, because the updater copies this ebuild as its template.

## What Changes

- Overlay revision `cmake-language-server-0.1.11-r1`:
  - Build tools are found under `BROOT`. The virtualenv's interpreter and its installed path are under `EPREFIX`.
  - pdm runs from a private copy in the build directory. Today a prefix build leaves 23 `.pyc` files in the live prefix that no package owns. The copy replaces the `addpredict` workaround, and the build stops if pdm does not use it.
- Three new offline smoke checks beside `version`:
  - `format` runs `cmake-format`.
  - `session` runs a short language-server exchange that uses `cmake` and `cmake-format`.
  - `no-stray-bytecode` fails if the build left bytecode for one Python version in another version's directory.
- The seed spec, which still describes 0.1.10 on Python 3.12, is updated. It states versions by rule, so it stays true after a bump.
- A test that the Python slot rewrite handles `${BROOT}` and `${EPREFIX}` paths. The rewrite itself does not change.
- The wiki records this result and the similar defects in `dev-util/codex-as-mcp`.

Native installs keep the same files.

## Non-goals

- Fixing `dev-util/codex-as-mcp`. The codex family is on hold, so its smoke cannot pass.
- Changes to update planning, `DepsAndAssets` Pdm materialization or the ebuild rewrites.
- Republishing the 0.1.11 deps asset. It is unchanged.
- Smoke of `USE=-format`, or running `src_test` in smoke.
- Stopping `.pyc` writes when a user runs pdm by hand in a prefix.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `dev-util-cmake-language-server-seed`: the install follows the installed prefix, pdm runs from a private copy, and version statements move from the 0.1.10 seed to the packaged version and chosen slot.
- `smoke-checks`: the `dev-util/cmake-language-server` definition gains the `format`, `session` and `no-stray-bytecode` checks.

## Impact

- Manager: `src/Smoke/Definitions.hs`, `test/Test/SmokeDefinitions.hs` and `test/Test/Pdm.hs`. No CLI, configuration, README or CONTRIBUTING change.
- Overlay (`mndz-overlay`, a separate repository with signed commits): one package commit with its Manifest and md5-cache.
- Wiki: `package-failure-prefix-smoke-handoff.md` section 4.3 and `package-failure-codex-handoff.md`.
