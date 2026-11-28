# Tasks

## 1. Regression fixtures and failing tests

- [x] 1.1 Pair the real pdfcraft 0.22.0 generated ebuild and 0.21.1 committed ebuild with their tag locks. Reconstruct deckcraft 0.19.1 and effectcraft 0.25.1 ebuilds from the November 26 and November 24 held `overlay.patch` files respectively, if access is authorized and the patches are available. Extract complete new-file hunks or apply to the recorded base in a scratch checkout. Verify the literal entries against the public tag locks and record provenance. If a patch is unavailable, use a labeled fixture from the surviving evidence and record the verification gap.
- [x] 1.2 Add failing coverage in `Test.Ecosystems` and `Test.EbuildEdit` for real lock and literal decisions. Cover 14 total names with 13 blocking for pdfcraft, two for deckcraft, eight for effectcraft, pdfcraft 0.21.1 passing, an unverified pair failing, a clean ebuild, identical rows, different checkout values at the same rev, and associative-array, single-line and multiline string literals. Cover git branch/tag/rev selectors resolved through the lock commit fragment and registry/path entries.
- [x] 1.3 Add failing orchestration coverage in `Test.Materialize` and `Test.Waves` or the existing update-spine harness. Assert zero calls to image ensure, materialize, Manifest, smoke, publish and hold for an all-rejected selection. Cover mixed and withheld work, reuse, unavailable or invalid locks, Codex filtering, and source ref consistency.

## 2. Implement the checks

- [x] 2.1 Add committed lock fetch, parsing and pre-admission rejection for `CargoGitTag`. Reuse authenticated bounded requests, bind the checked commit to apply, share the compatibility policy, and verify the preflight and scope tests with focused coverage.
- [x] 2.2 Validate literal entries after filtering and before packing, and validate reused text before overlay write. Verify literal-only full-path failures short-circuit pack and reuse failures short-circuit write. Confirm normal hard-fail and retention behavior with focused coverage.
- [x] 2.3 Document the reason, repeated failure behavior and existing exclusion workaround in README update usage. Check the text against the emitted diagnostic and the current CLI help.

## 3. Acceptance and quality gates

- [x] 3.1 Verify `update pdfcraft deckcraft effectcraft` against the affected PVs under normal connectivity in an isolated acceptance setup. Record elapsed time, exit 1, each package's complete duplicate diagnostic, zero container starts and zero held entries. If live tags advance, reproduce the same selection using the captured inputs under the normal update entry point. Verify the clean and 0.21.1 compatibility cases with regression coverage.
- [x] 3.2 Run `openspec validate reject-storytold-multi-rev-git-pins --strict` and `just check`. Mark tasks complete only when the relevant verification is green.

## Workflow follow-up

- At archive, sync the delta into the living `cargo-crates-assets` spec. Review the merged requirement text for temporary change wording and validate the merged capability.

