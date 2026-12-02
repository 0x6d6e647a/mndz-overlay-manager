# Proposal

## Why

Smoke-gating `dev-util/autolith` 0.72.2 fails on `forced-recovery`: after the installed active core is forced to exit 86, `autolith --version` now exits 86 with "Run autolith --pristine to start a pristine session." instead of recovering automatically. Upstream removed automatic recovery in 0.72.0 ("A fatal startup failure exits rather than opening recovery automatically. To enter recovery, run `autolith --recovery`."), and 0.71.1 is the last version that recovered on its own. The package is healthy (every other installed check passes); the smoke definition encodes a contract upstream no longer provides, so the update is held and every later Autolith bump will keep failing the gate.

## What Changes

- Replace the single `forced-recovery` installed check with two independent checks:
  - `forced-failure`: with the active core forced to fail, `autolith --version` exits with that status, prints the pristine-session advice, and does not start recovery (no recovery worktree is created).
  - `explicit-recovery`: with fresh user state and no injected failure, `autolith --recovery -- --version` clones the packaged commit, boots clean committed source, reports the installed PV, and exits 0.
- Hold `forced-failure` to the no-automatic-recovery contract only for versions from 0.72.0. An earlier version that stays in the overlay (the plain `amd64` lane's `0.71.1-r1`) keeps its automatic-recovery expectations, because that launcher still recovers on its own.
- Update the `dev-util/autolith` smoke definition (check list, expectations, timeouts) and its unit-test fixtures to match.
- Update the `smoke-checks` and `dev-util-autolith-seed` requirements that describe forced active failure as followed by automatic recovery.
- Change the overlay repo's `dev-util/autolith/files/installed-check` (separate repo, separate commit) to implement the two new check names.
- No change to the CLI, update flow, or other packages' definitions.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `smoke-checks`: the `dev-util/autolith` scenario states a forced active failure that does not recover automatically, plus explicit recovery to pristine committed source, instead of recovery after forced failure.
- `dev-util-autolith-seed`: operator smoke acceptance requires forced active failure to surface its status with pristine advice, and requires explicit recovery to boot pristine committed source.

## Impact

- `src/Smoke/Definitions.hs` (`autolithDef`) and `test/Test/SmokeDefinitions.hs` (`testAutolith`: check count 10 becomes 11, failure-isolation case).
- `openspec/specs/smoke-checks/spec.md`, `openspec/specs/dev-util-autolith-seed/spec.md` (via delta specs).
- Overlay repo `dev-util/autolith/files/installed-check` (outside this repository; must land before the held 0.72.2 is re-gated).
- Held entry `dev-util/autolith-0.72.2` (run `20261201T111015-0800-3652533.2023`) is re-gated after this change; no operator-facing README or CONTRIBUTING change is expected.

## Non-goals

- Not pinning or selecting a package version, and not changing package targets or PV selection.
- Not dropping the earlier-version contract while 0.71.x stays in the overlay; the 0.72.2 publish does not prune it, because the plain `amd64` lane still gates `0.71.1-r1`.
- Not changing the Autolith ebuild, its cores, or upstream's launcher.
- Not weakening the other installed checks (`active`, `recovery`, `inputs`, `runtime-data`, `git-parity`, `clone`, `bootstrap`, `registry`).
