# Tasks

## 1. Unfixed baselines

- [x] 1.1 Build disposable overlay snapshots for unfixed 0.67.47 and the held 0.70.0 candidate using its cached distfiles. Capture the installed-version failure and independently exercise the planned active probe, input coverage, ASDF metadata, onboarding, Git parity, bootstrap, and non-root clone assertions.
- [x] 1.2 Capture baseline recovery behavior with fresh user state and the original trust configuration. Record the successful recovery health probe where applicable and show its invalid-core control fails. Identify and verify a bounded offline registry and helper exercise with a missing or misdirected helper control.

## 2. Overlay revision

- [x] 2.1 Create 0.67.47-r1. Select tracked install files before fabricating provenance and building both cores. Stage the same payload, including VERSION, onboarding data, and a tracked offline bootstrap stub. Verify packaged HEAD, clean status including untracked files, and the stub's message and exit status.
- [x] 2.2 Add mandatory install-stage manifest and runtime-data validation. Verify both supported manifest shapes, provenance, and regular share-relative paths. Demonstrate Portage rejects a missing active input, absent onboarding, and a mismatched recovery commit with distinct diagnostics.
- [x] 2.3 Add the two wrapper-scoped Git trust entries and a consistent wrapper environment for smoke. Verify genuine non-root status and the exact trailing-slash clone on the root-owned package. Confirm packaged telemetry and installation-kind defaults. Verify any post-install active probe warning with an invalid probe.
- [x] 2.4 Prove a healthy active image on the fixed install. Force normal active execution to fail with the selective executable SBCL shim and confirm the injected status, pristine checkout at packaged HEAD, expected version, and exit 0.

## 3. Manager smoke and donor regression

- [x] 3.1 Update autolithDef with independent, bounded offline checks for the installed version, core and runtime inputs, runtime data and Git, recovery clone, forced recovery, bootstrap guidance, and relocated registry and helper behavior. Record the red baseline or fault control and fixed green result for each assertion.
- [x] 3.2 Verify a PV bump from a revised donor preserves the validator, provenance, wrapper, bootstrap and helper references while updating candidate-specific fields. Use the existing Sbcl apply verification path.

## 4. Integrated acceptance

- [x] 4.1 Run `openspec validate fix-autolith-install-set --strict` and the manager's `just check` (`hk check`). Run `just run smoke autolith` and record successful results for both planned SBCL lanes, including active and forced recovery checks.
- [x] 4.2 Have the operator perform the emerge and manual non-root trailing-slash clone with the wrapper environment. Capture the result. Regenerate metadata with `just run gencache autolith` and verify package-scoped overlay artifacts through the overlay's signed commit flow.
- [x] 4.3 Run a fresh `just run update autolith` and record the selected eligible release, passing gate logs before publication and signed commit, and the final overlay outcome.

## Workflow follow-up

- Sync the deltas into the living specs and scrub change-specific wording during closeout. Validate the merged requirements and archive using the repository's OpenSpec workflow.
