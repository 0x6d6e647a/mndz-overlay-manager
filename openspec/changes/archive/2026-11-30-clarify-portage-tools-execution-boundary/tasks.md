# Tasks

## 1. Tests for the execution boundary

- [x] 1.1 In `test/Test/ToolsContainer.hs`, add a test that passes every key of `secretMaterializeEnvKeys` and an `SSH_`-prefixed key through `toolsExecArgs` and asserts none appears in the argv. Verify with `just coverage "ToolsContainer"`.
- [x] 1.2 Add a test that builds `toolsCreateArgs` with `tccDistDir = Nothing` and asserts there is no distfiles mount while the managed-tree and overlay mounts remain. Verify with `just coverage "ToolsContainer"`.
- [x] 1.3 Name the new scenarios of `portage-tools-container` against the existing tests (`testEbuildInContainer`, `testEgencacheInContainer`, `testGencachePreflight`) in the test group's comments or test names, so each scenario has a covering test. Verify by reading the group list against the spec scenarios.

## 2. Spec merge and main-spec edits

- [x] 2.1 Rewrite the `hermetic-asset-materialize` Purpose line in `openspec/specs/hermetic-asset-materialize/spec.md` so it names the Portage tools container for Manifest and cache and no longer says Manifest stays on the host. Verify with `grep -n "Manifest stay on the host" openspec/specs/hermetic-asset-materialize/spec.md` returning nothing.
- [x] 2.2 Confirm the deltas (`hermetic-asset-materialize`, `portage-tools-container`, `manager-distfiles`, `project-docs`) merge into the main specs without residual delta language. Verify with `openspec validate clarify-portage-tools-execution-boundary` and a grep of the four main specs for "in this change" and "as today".
- [x] 2.3 Confirm no main spec still says `ebuild … manifest` or `egencache` remain on the host. Verify with `grep -rn -E "(manifest|egencache).*(remain|stay) on the host" openspec/specs` returning nothing after merge.

## 3. Project documentation

- [x] 3.1 Update the `README.md` runtime note (the paragraph that says overlay/assets worktrees stay on the host) to state that git operations, credentials and the assets worktree stay on the host and that Portage tools run in the tools container against the bind-mounted overlay. Verify by reading it against the new `project-docs` item 3.
- [x] 3.2 Check the README `update` description (full-path materialize, reuse, Manifest and md5-cache) for host-execution readings and align it with the `portage-tools-container` requirement. Verify with `grep -n -E "ebuild … manifest|egencache" README.md`.
- [x] 3.3 Confirm `CONTRIBUTING.md` and `AGENTS.md` need no change, or change them in this same change if they state where Portage tools run. Verify with `grep -n -i -E "egencache|ebuild … manifest" CONTRIBUTING.md AGENTS.md`.

## 4. Gates

- [x] 4.1 Run `openspec validate clarify-portage-tools-execution-boundary` and confirm it passes. The only `--strict` warnings are the length of the two MODIFIED blocks that were already over 500 characters.
- [x] 4.2 Run `just check` from the repository root and confirm it is green. Mark tasks complete only after this passes.
