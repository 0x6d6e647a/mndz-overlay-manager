# Design

## Context

See proposal.md for why. Current state, observed in the 0.72.2 smoke run (`20261201T111015-0800-3652533.2023`) and the upstream tarballs:

- `autolithDef` in `src/Smoke/Definitions.hs` runs `installedCheck` checks that dispatch to the packaged `/usr/lib*/autolith/libexec/installed-check <name>`. That script is overlay-owned (`dev-util/autolith/files/installed-check`, installed by the ebuild) and lives in the overlay repo, not here.
- The `forced-recovery` branch of that script shims `AUTOLITH_SBCL` so the active core exits 86, runs `autolith --version` under `set -e`, then inspects `$XDG_DATA_HOME/autolith/recovery-worktrees/*/`. The manager asserts exit 0 and the lines "Active Autolith exited with status 86.", "Starting clean committed source", "Pristine checkout at", and the version line.
- Upstream 0.72.x `bin/autolith` calls `run_recovery` only for status 75 (explicit rollback) or when `--recovery` is passed. Any other active failure prints "Run autolith --pristine to start a pristine session." and exits with the status. "Active Autolith exited with status N." no longer exists in `recovery/runtime.lisp`.
- Upstream's own `script/check.lisp` exercises recovery by passing `-- --version` to the recovery image. Recovery without `--status` or a generation boots pristine committed source with `--pristine` forwarded.
- `test/Test/SmokeDefinitions.hs` `testAutolith` fixes the check count at 10 and has an isolation case for `active` and `forced-recovery`.

## Goals / Non-Goals

**Goals:**

- Smoke definition and installed-check match upstream's explicit-recovery contract.
- A regression in either behavior (failure unexpectedly auto-recovers; explicit recovery stops working) fails exactly one check.
- Keep forced active failure in the gate, so the failure path is still proven to exit loudly.

**Non-Goals:**

- No version-gated expectations beyond `forced-failure` (D6).
- No change to how `installedCheck` dispatches, to timeouts policy, or to other checks' definitions.
- No change to the Portage-tools container or smoke runner.

## Decisions

### D1: Split into two checks (chosen: B)

`forced-failure` and `explicit-recovery` replace `forced-recovery`. Alternatives: one two-step check (A), which reports one failure for two causes; dropping the check (C), which leaves nothing proving recovery boots pristine source. Two checks keep the failure-attribution rule from `smoke-checks` ("checks are named and independent") and give 11 checks in total.

### D2: `forced-failure` pins "no automatic recovery"

It keeps the SBCL shim, tolerates the non-zero exit (the script must capture the status instead of dying under `set -e`), and then asserts that:

- the status is 86;
- stderr contains "Injected active execution failure (86)" and "Run autolith --pristine to start a pristine session.";
- no `recovery-worktrees` entry exists.

Alternative: only assert exit 86. That would let a future upstream that quietly restores auto-recovery pass this check while changing the contract the spec states.

### D3: `explicit-recovery` needs no shim

It runs `autolith --recovery -- --version` with fresh `HOME`/XDG state (the script already creates a throwaway `HOME`). Recovery's job here is independent of the active core, so a shim would only couple the checks. It keeps the existing post-conditions (one `recovery-worktrees/*/`, HEAD equals packaged commit, clean porcelain, "Pristine checkout at <commit>") and adds "Starting clean committed source" plus the `autolith version <PV>` line. "Active Autolith exited with status 86." is dropped from the expectations.

### D4: Manager-side expectations

`Definitions.hs` replaces the `forced-recovery` entry with two `installedCheck` entries. `forced-failure` uses a short bound and `exitsWith 86` plus `outputContains` on the advice line (stdout and stderr are both searched by `outputContains`, as the existing checks rely on). `explicit-recovery` keeps the 600 s bound for the clone and cold boot, plus `installedVersion`. The `testAutolith` fixture gains per-check outcomes, the command count becomes 11, and the isolation test asserts that breaking only one of the two checks fails only that check.

### D6: `forced-failure` is gated by version (added after the first 0.72.2 run)

The 0.72.2 publish does not prune 0.71.1: the plain `amd64` lane keeps it as `0.71.1-r1`, and that unit is gated with the same definition. Its launcher still recovers automatically, so the first run timed out at 60 s (clone and cold boot) and, with a longer bound, would still fail the status-86 assertion. Alternatives: accept either contract in one check (loses the pin on 0.72+), or skip the revbump (a policy change outside this change). Chosen: the contract follows the version under test.

- Manager: `forced-failure` has a 600 s bound. For a PV below 0.72.0 it expects the old flow (`exitsWith 0`, "Active Autolith exited with status 86.", "Starting clean committed source", "Pristine checkout at", the version line). From 0.72.0 it expects D2. An unparseable PV takes the 0.72 contract.
- Overlay script: `forced-failure` reads the packaged `VERSION` and runs the old flow for a version below 0.72.0, otherwise D2.

The old flow goes away when no version below 0.72.0 remains in the overlay.

### D5: Overlay repo change is a prerequisite

The script that implements the names lives in the overlay repo. It ships to users inside the ebuild, but only the smoke consumes it. The overlay commit must land before the held 0.72.2 is re-gated; resuming against the old script would fail on the unknown check name (`exit 64`).

## Risks / Trade-offs

- [`autolith --recovery -- --version` may not forward `--version` (launcher may intercept it)] → First verified by re-gating 0.72.2. Upstream's own check passes `-- --version` to the recovery image directly, so the fallback is invoking the recovery core the same way. This stays a task detail and does not change the specs.
- [Overlay and manager land in two repos and two commits] → Order the tasks so the overlay `installed-check` is committed first; the manager check names fail loudly (`exit 64`) if it is not.
- [Pinning "no automatic recovery" will need revisiting if upstream restores it] → Intended: the spec states the contract, and the smoke failure is the signal to update both.
- [An earlier version stays in the overlay] → Held to its own contract by D6; the branch is removed with the last such version.

## Migration Plan

1. Land the overlay `installed-check` change and run the two new check names by hand against an installed 0.72.2 as a non-root user.
2. Land the manager change behind `just check`.
3. Re-gate the held 0.72.2 (`resume`); a green smoke publishes and commits as usual.
4. Rollback: revert the manager commit and the overlay commit together; the held entry is unaffected.
