# Tasks

## 1. Manager: smoke checks and rewrite test

- [x] 1.1 In `src/Smoke/Definitions.hs`, add the `format`, `session` and `no-stray-bytecode` checks to `cmakeLanguageServerDef` (design D4). Verify that the definition lists `version`, `format`, `session` and `no-stray-bytecode` in that order, none declares network, and `definitionErrors` stays empty.
- [x] 1.2 Cover the definition in `test/Test/SmokeDefinitions.hs`, in native and prefix contexts. Verify with `just coverage SmokeDefinitions` that:
  - each check fails on its own;
  - every `Content-Length` in the session input matches its body;
  - `session` fails without `add_executable`, without `project(x)`, and on a non-zero exit;
  - the real `no-stray-bytecode` script, run on a scratch tree, passes on matching bytecode, names a `cpython-313.pyc` under `python3.14`, and fails when no Python directory exists;
  - the EPREFIX audit passes.
- [x] 1.3 In `test/Test/Pdm.hs`, test that `ensurePythonSlot` rewrites `${BROOT}/usr/bin/python3.13` and `${EPREFIX}/usr/bin/python3.13` to a new slot and keeps both variables. Verify with `just coverage Pdm`.
- [x] 1.4 Edit the Purpose of `openspec/specs/dev-util-cmake-language-server-seed/spec.md` so it no longer names the `0.1.10` seed (design D5). Verify that `grep '0\.1\.10'` finds nothing in the Purpose.
- [x] 1.5 Confirm that README and CONTRIBUTING describe none of these checks, then run `openspec validate fix-prefix-cmake-language-server --strict` and `just check`. Verify that both pass.

## 2. Overlay: cmake-language-server-0.1.11-r1

This group runs in the sibling `mndz-overlay` repository. Check its working tree first and leave unrelated changes alone.

- [x] 2.1 Rename the ebuild to `-r1` with plain `mv`, apply the paths in design D1, and correct the "slot 3.12" keyword comment. Verify with `bash -n`, and with `grep` that no `/usr/bin/python` or `/usr/lib/python-exec` path in code lacks `${BROOT}` or `${EPREFIX}`.
- [x] 2.2 Replace `pdm_predict_host_bytecode` with the private copy, wrapper and guard (design D2 and D3), used by both phases. Verify that no `addpredict` or bare `pdm` call remains.
- [x] 2.3 In throwaway containers from the smoke images, with a scratch copy of the overlay, verify:
  - with `FEATURES=test USE=test`, `src_test` passes natively and in a prefix (13 passed, 3 deselected in the earlier prefix run);
  - the prefix build adds no file under `usr/lib/python3*`;
  - the guard stops the build and names the module when the `.dist-info` copies are left out;
  - the native `-r1` image matches 0.1.11's in file list, modes, links and text file contents.
- [x] 2.4 On the operator's TTY, run `just run gencache cmake-language-server` with nothing staged in the overlay. Verify that only this package and its cache entry changed, and that the `DIST` lines are unchanged.
- [x] 2.5 After the operator confirms, make sure the overlay has one signed commit, `dev-util/cmake-language-server: 0.1.11-r1`, including anything `gencache` committed. Verify with `git log --show-signature -1`.

## 3. Prove and publish

- [x] 3.1 Run `just run smoke --type all cmake-language-server`. Verify that both runs pass all four checks.
- [x] 3.2 Show that `no-stray-bytecode` catches the defect: run prefix smoke with `--overlay-path` on a scratch git copy of the overlay whose ebuild runs pdm from the live tree without the guard. Verify that only that check fails and that it names `cpython-313.pyc` files.
- [x] 3.3 Push the overlay after the operator confirms. Verify that `HEAD` matches `origin/master`.

## 4. Wiki

- [x] 4.1 In `package-failure-prefix-smoke-handoff.md`, mark the cmake-language-server row of section 4.3 resolved, with the run id from 3.1 and the two failures it hid. Verify that the row names the run.
- [x] 4.2 In `package-failure-codex-handoff.md`, record the codex-as-mcp prefix defects: two `uv --python /usr/bin/python3.13` arguments, and an installed wrapper that uses `PATH=/usr/bin` and `exec /usr/lib/codex-as-mcp/bin/python`. Correct section 8.3, which says nothing is open. Verify each path against the live ebuild.

## Workflow follow-up

- At archive, sync the deltas into the living `smoke-checks` and `dev-util-cmake-language-server-seed` specs.
