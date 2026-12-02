# Tasks

## 1. Overlay installed-check (overlay repo, `dev-util/autolith/files/installed-check`)

- [x] 1.1 Replace the `forced-recovery` branch with `forced-failure`: keep the SBCL shim, capture the launcher status without aborting under `set -e`, require status 86, require the "Run autolith --pristine to start a pristine session." advice on stderr, and require that no `recovery-worktrees/*/` entry exists. Verify with `bash -n` and a hand run of the branch with the shim against the packaged launcher in a throwaway `HOME` (re-exits 86 on a 0.72.x launcher so the manager's `exitsWith 86` holds; against a 0.71.1 launcher, which recovers on its own, it exits 1).
- [x] 1.2 Add an `explicit-recovery` branch: fresh `HOME`, no shim, run `autolith --recovery -- --version`, then assert exactly one `recovery-worktrees/*/` at the packaged HEAD with an empty porcelain status, and print `Pristine checkout at <commit>`. Verify with `bash -n` and a hand run that prints "Starting clean committed source", the `autolith version <PV>` line, and the checkout line. If the launcher intercepts `--version`, invoke the recovery core the way upstream's `script/check.lisp` does (see design D5 risk) and note the choice in the script.
- [x] 1.3 Remove the old `forced-recovery` branch name, so an unknown name still exits 64. Verify with `installed-check forced-recovery` exiting 64.
- [x] 1.4 Commit in the overlay repo (a `dev-util/autolith:` commit, per that repo's style). Verify with `git log -1 -- dev-util/autolith/files/installed-check`; this lands before tasks 3.x.

- [x] 1.5 Gate `forced-failure` in the overlay script by the packaged `VERSION`: below 0.72.0 run the automatic-recovery flow, otherwise the 1.1 flow. Verify with stand-in launchers for both contracts across `VERSION` 0.71.1, 0.72.0, 0.72.2, 0.9.9 and 0.100.0 (design D6). Commit in the overlay repo.

## 2. Manager smoke definition and tests

- [x] 2.1 In `src/Smoke/Definitions.hs` (`autolithDef`), replace the `forced-recovery` `installedCheck` with `forced-failure` (bound superseded by 2.4; `exitsWith 86`; `outputContains` "Injected active execution failure (86)" and "Run autolith --pristine to start a pristine session."; lacks "Starting clean committed source") and `explicit-recovery` (600 s; `exitsWith 0`; `outputContains` "Starting clean committed source" and "Pristine checkout at"; `installedVersion`). Verify with `just build-release` compiling cleanly.
- [x] 2.2 Update `testAutolith` in `test/Test/SmokeDefinitions.hs`: new per-check outcomes for both names, expected command count 11, and the isolation case that makes only `forced-failure` fail when failure auto-recovers and only `explicit-recovery` fail when recovery output is missing. Verify with `just coverage Autolith` passing and by reverting one expectation to see the matching case fail.
- [x] 2.3 Check docs against `project-docs`: confirm no README/CONTRIBUTING/AGENTS text names `forced-recovery` or the old Autolith acceptance (`grep -rn "forced-recovery" README.md CONTRIBUTING.md AGENTS.md openspec/specs`). Verify the grep output is empty after SoT merge, or update the files in this change.
- [x] 2.4 Gate the `forced-failure` expectations in `autolithDef` by PV (design D6) with a 600 s bound, and extend `testAutolith` with a case at 0.71.1 (old contract passes, new contract fails) and at 0.72.0 (old contract fails). Verify with `just coverage "automatic recovery"` and `just coverage "independent offline"` passing.

## 3. Spec merge and gate

- [x] 3.1 Run `openspec validate fix-autolith-recovery-contract --strict` and fix findings. Verify exit 0.
- [x] 3.2 Run `just check` (full gate, including release build, stan, and weeder). Verify it is green before marking 2.x done.

## 4. Re-gate the held update

- [x] 4.1 With the overlay commit from 1.4 in place and the manager built from this change, resume or re-run the held `dev-util/autolith` 0.72.2 update. Verify all 11 installed checks pass for the `dev-lisp/sbcl ~amd64` lane (and the plain `amd64` lane when the policy requires it) and the unit publishes and commits. If `--recovery -- --version` misbehaves, return to 1.2 rather than weakening the expectation.

## Workflow follow-up

- Archive and sync specs with `mndz-openspec-finish` after 4.1.
- Update the held-entry note in the wiki handoff section only if the resume path changed behavior.
