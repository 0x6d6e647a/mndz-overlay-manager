# Tasks

## 1. Bun rewrite

- [x] 1.1 Tighten `testBunExactInvocationRewrite` in `test/Test/EbuildEdit.hs` and the opencode apply test in `test/Test/Materialize.hs` to compare the full `bun-1.4.2 --bun ./script/build.ts` invocation and reject `--bun-1.4.2`. Include `--skip-ripgrep` in both donor bodies and assert that it is kept. Verify that both tests fail against the current rewrite.
- [x] 1.2 Change `rewriteBunCommandTokens` in `src/Update/EbuildEdit.hs` to leave `bun` unchanged when a hyphen precedes it. Verify that the tests from 1.1 pass.

## 2. Opencode search check

- [x] 2.1 Replace the opencode floor definition in `src/Smoke/Definitions.hs` with one that keeps the version check and adds the offline `search` check from the design. Cover it in `test/Test/SmokeDefinitions.hs`: the check passes on a result that lists the file, and fails on a non-zero exit or a result without the file. Verify with `just test Smoke`.
- [x] 2.2 Run `openspec validate fix-opencode-offline-ripgrep --strict` and `just check`. Verify that both pass.

## 3. Overlay revision

Complete these steps in the sibling `mndz-overlay` repository.

- [x] 3.1 Rename `opencode-2.4.3.ebuild` to `opencode-2.4.3-r1.ebuild`. In both `build.ts` calls, restore `--bun`, add `--skip-ripgrep`, and add a `die` message. Regenerate the Manifest and md5-cache. Verify that the diff contains only `dev-util/opencode` and its md5-cache entries, and that the Manifest `DIST` lines are unchanged.
- [x] 3.2 Commit the revision as `dev-util/opencode: 2.4.3-r1` after the operator confirms, then run `just run smoke --type all dev-util/opencode` in the manager. Verify that the `version` and `search` checks pass in the native and prefix runs.
- [x] 3.3 Push the overlay commit after the operator confirms. Verify that the overlay branch matches its upstream.

## 4. Publish the new version

- [x] 4.1 Run `just run update dev-util/opencode` after the operator confirms. Verify that 2.4.5 (or the newer version `update` selects) passes the native and prefix gates and that its overlay commit is pushed.
- [x] 4.2 Inspect the published ebuild. Verify that both `build.ts` calls contain `--bun` and `--skip-ripgrep`, and that no `--bun-<version>` remains.

## Workflow follow-up

- At archive, sync the deltas into the living `bun-deps-assets` and `smoke-checks` specs.
- Mark section 4 of the wiki handoff `package-failure-native-gate-2026-12-06-handoff.md` as resolved. Its wordcraft and cargo-llvm-cov sections stay open.
