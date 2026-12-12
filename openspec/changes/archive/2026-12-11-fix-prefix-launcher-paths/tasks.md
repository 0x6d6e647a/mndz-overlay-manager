# Tasks

## 1. Manager: node-gyp configure smoke check

- [x] 1.1 Add the offline `configure` check from design D4 to the `dev-build/node-gyp` definition in `src/Smoke/Definitions.hs` (scratch `binding.gyp`, `env -u npm_config_nodedir -u npm_config_python -u PYTHON node-gyp configure`, pass on exit `0` plus `build/config.gypi`, 300 s timeout, no network). Verify that the definition lists `version` then `configure` and declares no network.
- [x] 1.2 Cover it in `test/Test/SmokeDefinitions.hs`, in the style of the cargo-llvm-cov case: both checks pass when configure succeeds and the file exists; only `configure` fails when the command fails or `build/config.gypi` is missing; the check does not attach the network. Verify with `just test SmokeDefinitions`.
- [x] 1.3 Confirm that README and CONTRIBUTING describe neither the node-gyp or claude-agent-acp wrapper defaults nor per-package smoke checks, so no project doc changes (`grep -n -i 'node-gyp\|claude-agent-acp' README.md CONTRIBUTING.md`). Verify that the only matches are about the materialize image.
- [x] 1.4 Run `openspec validate fix-prefix-launcher-paths --strict` and `just check`. Verify that `just check` passes and that the only validation findings are the two inherited long-description warnings on the MODIFIED requirements "Global prefix install and PATH wrapper" (514 characters in the living spec) and "Installed command name" (1,126). Those blocks are kept whole, not split, unless the operator asks.

## 2. Overlay: dev-build/node-gyp 13.1.0-r1

Complete these steps in the sibling `mndz-overlay` repository.

- [x] 2.1 Add `files/node-gyp`: a `#!/bin/sh` wrapper with the three defaults as native paths (`npm_config_nodedir=/usr`, `npm_config_python=/usr/bin/python3`, `PYTHON=/usr/bin/python3`), no `npm_config_offline`, and `exec node @ENTRY@ "$@"` (unquoted, as in 13.1.0, so native output stays byte-identical). Verify with `sh -n` and `shellcheck`.
- [x] 2.2 Rename `node-gyp-13.1.0.ebuild` to `node-gyp-13.1.0-r1.ebuild`. `inherit prefix`, and replace the heredoc as in design D1: copy to `${T}`, substitute `${gyp_js#"${ED}"}` for `@ENTRY@` (with a comment that this must come before `hprefixify`), `hprefixify`, `newbin`. Regenerate the Manifest and md5-cache. Verify that the diff touches only `dev-build/node-gyp` and its md5-cache entries and that the Manifest `DIST` lines are unchanged.
- [x] 2.3 Verify the native output: `ebuild … install` with an empty `EPREFIX` installs a `/usr/bin/node-gyp` identical to the one from 13.1.0 (`diff` against the old install image or the generated text).
- [x] 2.4 Commit `dev-build/node-gyp: 13.1.0-r1` (signed) after the operator confirms. Verify with `git log --show-signature -1`.

## 3. Overlay: dev-util/claude-agent-acp 0.114.0-r1

- [x] 3.1 Add `files/claude-agent-acp`: a `#!/bin/sh` wrapper that exports `CLAUDE_CODE_EXECUTABLE=/opt/bin/claude` only when the variable is unset (`${CLAUDE_CODE_EXECUTABLE+x}` test), then `exec node "@ENTRY@" "$@"`. Verify with `sh -n` and `shellcheck`.
- [x] 3.2 Rename to `claude-agent-acp-0.114.0-r1.ebuild`. `inherit prefix`, and in the default-USE branch replace the heredoc as in design D1 (substitute `${entries[0]#"${ED}"}`, then `hprefixify`, then `dobin`). Leave `dostrip -x "${claude#"${ED}"}"`, `QA_PREBUILT`, the bundled and external branches and `src_test` unchanged. Regenerate the Manifest and md5-cache. Verify the same diff and `DIST` conditions as 2.2.
- [x] 3.3 Verify the native output: with both harness flags off, the installed wrapper is identical to the one from 0.114.0.
- [x] 3.4 Commit `dev-util/claude-agent-acp: 0.114.0-r1` (signed) after the operator confirms. Verify the signature.

## 4. Overlay: dev-util/autolith 0.71.1-r2 and 0.72.2-r1

- [x] 4.1 Rename `autolith-0.71.1-r1.ebuild` to `-r2` and `autolith-0.72.2.ebuild` to `-r1`. In each, change `gentoo_src` and the three `: "${SBCL_HOME:=…}"` defaults to `${BROOT}/usr/$(get_libdir)/sbcl[/src]` (design D3), keeping the `:=` form and the installed `dosym -r`. Verify with `grep -n '"/usr/$(get_libdir)/sbcl' dev-util/autolith/*.ebuild` that only the `dosym -r` line remains.
- [x] 4.2 Regenerate the Manifest and md5-cache. Verify that the diff touches only `dev-util/autolith` and its md5-cache entries and that the Manifest `DIST` lines are unchanged.
- [x] 4.3 Commit `dev-util/autolith: 0.71.1-r2, 0.72.2-r1` (signed) after the operator confirms. Verify the signature.

## 5. Smoke both types and push

- [x] 5.1 Run `just run smoke --type all dev-build/node-gyp dev-util/claude-agent-acp dev-util/autolith` in the manager after the operator confirms. Verify that every native and prefix run passes, including node-gyp's `configure` in both types and every autolith check for both retained versions. A nodejs-26 `~amd64` prefix lane that fails on handoff 4.6 is recorded, not fixed. Any other new prefix failure is recorded in the wiki handoff (design risks) before going on.
- [x] 5.2 Check the prefix install logs or the installed files from 5.1. Verify that the node-gyp and claude-agent-acp wrappers name `/home/prefix/gentoo` exactly once per path and that the shebang is prefixed.
- [x] 5.3 Push the overlay after the operator confirms. Verify that the overlay branch matches its upstream.

## 6. Publish and release the cascade

- [x] 6.1 Run `just run update --exclude 'codex codex-acp codex-as-mcp openspec rulesync'` after the operator confirms. Do not reuse the held node-gyp 13.2.0 entry. Verify that node-gyp 13.2.0 (or newer) is generated from the `-r1` template (its ebuild has the `files/` wrapper step) and passes every lane except a nodejs-26 `~amd64` prefix lane, which fails on handoff 4.6. Publishing it, and the gates of the units that cascaded on 2026-12-11, wait on the 4.6 runtime-lane fix (decided 2026-12-11: close this change against 4.6) and a later `update`.
- [x] 6.2 Inspect the run's held entries. Verify that every hold is a known handoff 4.1, 4.2, 4.5 or 4.6 unit, or a unit that cascaded on node-gyp (handoff 8.3), or record each other hold, with its cause, in the wiki handoff.
- [x] 6.3 Update the wiki handoff `package-failure-prefix-smoke-handoff.md`: mark 4.4 and the autolith row of 4.3 resolved with the run ids from 5.1 and 6.1, add the run to section 8, and adjust section 5. Verify that sections 4.4, 5 and 8 name the runs.

## Workflow follow-up

- At archive, sync the deltas into the living `dev-build-node-gyp-seed`, `dev-util-claude-agent-acp-seed`, `dev-util-autolith-seed` and `smoke-checks` specs.
- The cascade coupling (handoff 8.3, the `gateEnsure` lead in `src/Update/Spine.hs`) stays open as its own investigation.
