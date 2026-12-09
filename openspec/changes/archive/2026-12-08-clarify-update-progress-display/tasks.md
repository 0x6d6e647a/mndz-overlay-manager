# Tasks

## 1. Shared progress renderer

- [x] 1.1 Add two-space gaps to the aligned text columns in `CLI.Progress` and account for them in terminal-cell width calculations. Extend the existing progress tests to verify both gaps on the widest row, bar and fraction spacing, and the single-space fallback at the width boundary.

## 2. Update apply progress

- [x] 2.1 Add optional version display data to apply rows while preserving package identity, state grouping, sort order, and counts. Carry the exact version through version-scoped GitMvAndManifest and DepsAndAssets steps, waits, and publication. Verify that package-wide work clears the version and that one package still contributes one row and one completion.
- [x] 2.2 Format gate actions with the smoke type, stage, and lane. Use the current planned ebuild version for each retained-version run in a prune gate. Verify the initial and staged native and prefix labels, lane presence and absence, retained-version transitions, and the existing full-atom failure diagnostics.
- [x] 2.3 Update the README's interactive progress description to match the tested version-label and smoke-action behavior.

## 3. Integration verification

- [x] 3.1 Validate the change with `openspec validate clarify-update-progress-display --strict` and run the full repository gate with `just check` (which runs `hk check`).

## Workflow follow-up

- When archiving, merge the delta into the living `cli-activity` spec and check that the merged requirements retain the existing scenarios and contain no change-specific wording.
