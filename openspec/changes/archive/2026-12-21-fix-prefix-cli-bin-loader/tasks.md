# Tasks

## 1. Manager: smoke definitions for deno-bin and kiro-cli-bin

- [x] 1.1 In `src/Smoke/Definitions.hs`, move `dev-lang/deno-bin` out of the floor group into `denoBinDef` (design D6).
  - Checks: `version`, `eval`, `update-check`, `upgrade-guard`. `upgrade-guard` branches on `ccEprefix`: `555` in a prefix, `755` natively.
  - `sdPackageUse = ["dev-lang/deno-bin bash-completion"]`.
  - Verify: the definition lists the four checks in order, none declares network, and `definitionErrors` stays empty.
- [x] 1.2 Replace the `dev-util/kiro-cli-bin` entry with `kiroCliDef` (D6).
  - Checks, in order: `version`, `runtime-loads`, `v3-acp` (`timeoutAfter` 120 s, no exit expectation), `no-home`, `auto-update`, `runtime-lock`.
  - `auto-update` and `runtime-lock` branch on `ccEprefix`.
  - The `v3-acp` script sets `KIRO_API_KEY=smoke-placeholder` and `KIRO_NO_AUTO_UPDATE=1` inside the script.
  - Verify: order, offline, the timeout, and that no command sets environment pairs through `cmdEnv`, since an env.d value would override them in a prefix.
- [x] 1.3 Cover both definitions in `test/Test/SmokeDefinitions.hs`, with native and prefix (`/home/prefix/gentoo`) contexts.
  - deno: `eval` passes on the PV and fails without it. `update-check` fails when the variable is unset. `upgrade-guard` fails on `755` in a prefix and on `555` natively.
  - kiro-cli: `runtime-loads` fails on `not found` and on zero or two runtime directories. `v3-acp` passes with both results whatever the exit status, and fails without `"id":2,"result"`. `no-home` fails when the runtime exists. `auto-update` passes on `1` in a prefix and on unset natively, and fails the other way round. `runtime-lock` follows the same pattern as `upgrade-guard`.
  - Verify with `just coverage SmokeDefinitions`.
- [x] 1.4 Confirm that README and CONTRIBUTING describe no per-package smoke checks for these packages: `grep -n -i 'deno\|kiro-cli' README.md CONTRIBUTING.md` turns up only general examples, so no doc change is needed. Then run `openspec validate fix-prefix-cli-bin-loader --strict` and `just check`. Verify that both pass.

## 2. Overlay: mndz-prefix-loader eclass

Groups 2 to 5 run in the sibling `mndz-overlay` repository unless a task names the manager.

- [x] 2.1 Add `eclass/mndz-prefix-loader.eclass` (design D1).
  - EAPI 8 guard, `@ECLASS`/`@MAINTAINER`/`@BLURB`/`@DESCRIPTION` like `mndz-cargo.eclass`, `BDEPEND="prefix? ( dev-util/patchelf )"`, and `mndz-prefix-loader_set <dir> [skip...]`.
  - The comment explains why a prefix needs this and why `chrome-sandbox` is skipped.
  - Verify with `bash -n` and `shellcheck -s bash`, then run the function in a scratch directory (never in the overlay):
    - with `USE=prefix` stubbed, on a copy of the deno and kiro-cli runtime trees, it patches `deno`, `kiro-cli`, `node` and `bun` only, and skips `rg`, the `.so`/`.node` files and any named skip;
    - without prefix it is a no-op.

## 3. Overlay: Electron pair moves to the eclass

- [x] 3.1 Rename `dev-util/grok-bot-bin/grok-bot-bin-1.14.0.ebuild` to `-1.14.0-r1.ebuild` and edit it:
  - `inherit mndz-prefix-loader prefix unpacker xdg`;
  - drop its own patchelf `BDEPEND`;
  - replace the inline scan and comment with `mndz-prefix-loader_set "${ED}/opt/Grok Bot" chrome-sandbox`.
  - Verify: `grep -n 'patchelf' dev-util/grok-bot-bin/*.ebuild` shows no inline scan, and only `-r1` exists.
- [x] 3.2 Do the same for `dev-util/kiro-ide-bin/kiro-ide-bin-1.7.61.ebuild` → `-1.7.61-r1.ebuild`, using `mndz-prefix-loader_set "${ED}/usr/share/kiro" chrome-sandbox`. Verify the same way.
- [x] 3.3 Regenerate Manifest and md5-cache from the manager on the operator's TTY: `just run gencache grok-bot-bin kiro-ide-bin`. Verify that the diff touches only these packages and their cache entries, that `_eclasses_` names `mndz-prefix-loader`, and that the Manifest `DIST` lines are unchanged.
- [x] 3.4 Verify the images are unchanged: `ebuild … install` of each `-r1` against its previous revision, natively and with `EPREFIX=/home/prefix/gentoo` in a throwaway container from the prefix image, gives byte-identical image trees. The prefix log has the same `interpreter set:` lines, and `chrome-sandbox` keeps the host loader.
- [x] 3.5 Commit `dev-util/grok-bot-bin: 1.14.0-r1` and `dev-util/kiro-ide-bin: 1.7.61-r1`, signed, with the eclass in the first commit, after the operator confirms. Verify each with `git log --show-signature -1`.

## 4. Overlay: deno-bin-2.9.8-r1 and kiro-cli-bin-3.8.1-r1

- [x] 4.1 Rename `dev-lang/deno-bin/deno-bin-2.9.8.ebuild` to `-r1` and apply design D2:
  - `inherit mndz-prefix-loader shell-completion`;
  - `src_prepare` runs `default`, then `mndz-prefix-loader_set "${S}"`;
  - `newenvd - 50deno-bin <<<'DENO_NO_UPDATE_CHECK=1'`;
  - `use prefix && fperms 0555 /usr/bin/deno`;
  - the prefix `pkg_postinst` elogs that the dev-lang-deno-bin-seed spec names.
  - Verify with `grep` that only `-r1` exists and holds each form.
- [x] 4.2 Rename `dev-util/kiro-cli-bin/kiro-cli-bin-3.8.1.ebuild` to `-r1` and apply design D3–D5:
  - `inherit mndz-prefix-loader`;
  - `src_prepare` patches `${S}/bin`;
  - in `src_install`, the glibc `extract-runtime` with `HOME`/`TMPDIR` under `${T}`, the `.complete` die check, removal of the `*.lock` files, and the runtime scan;
  - the prefix env.d file;
  - `QA_PREBUILT="usr/bin/kiro-cli usr/lib/kiro-cli/*"`;
  - the prefix lock and unlock in `pkg_preinst`, `pkg_prerm` and `pkg_postinst`;
  - the elogs.
  - Verify with `grep` that only `-r1` exists, there is no wrapper and no `install.sh`, and `KIRO_NO_AUTO_UPDATE` appears only under `use prefix`.
- [x] 4.3 Regenerate Manifest and md5-cache: `just run gencache deno-bin kiro-cli-bin`, on the operator's TTY. Verify that the diff touches only these packages and their cache entries, and that the `DIST` lines are unchanged.
- [x] 4.4 Prefix lock lifecycle, in a throwaway container from the prefix image with real `emerge` as the prefix user: merge `kiro-cli-bin-3.8.1-r1`, reinstall it, then unmerge it.
  - Each step succeeds.
  - After each merge, `/usr/lib/kiro-cli` and its runtime directory are `555`.
  - `kiro-cli _ extract-runtime` fails with a permission error and leaves `node` patched.
  - The unmerge removes `/usr/lib/kiro-cli`.
- [x] 4.5 Commit `dev-lang/deno-bin: 2.9.8-r1` and `dev-util/kiro-cli-bin: 3.8.1-r1`, signed, after the operator confirms. Verify the signatures.

## 5. Smoke all four packages and push

- [x] 5.1 After the operator confirms, run `just run smoke --type all deno-bin kiro-cli-bin grok-bot-bin kiro-ide-bin` from the manager.
  - All eight runs pass every check.
  - The deno prefix build log shows `interpreter set: …/deno` before `src_compile`.
  - The kiro-cli prefix log shows `interpreter set:` for `kiro-cli`, `node` and `bun`.
  - If `v3-acp` or the build-time `extract-runtime` fails in a prefix, record the log in the wiki handoff and stop before 5.2.
- [x] 5.2 Push the overlay after the operator confirms. Verify that `HEAD` matches `origin/master`.

## 6. Publish and hand off

- [x] 6.1 Run `just run update deno-bin kiro-cli-bin` on the operator's TTY after they confirm. Do not resume the held 2026-12-15 entries. Verify that deno-bin 2.9.9+ and kiro-cli-bin 3.10.3+ are GitMv renames of the `-r1` templates, pass every native and prefix gate, and are published.
- [x] 6.2 Update the wiki handoff `package-failure-prefix-smoke-handoff.md`:
  - mark §4.1 resolved with the run ids from 5.1 and 6.1, and add the `update` to §8;
  - add handoffs for musl V3 (`KIRO_KAS_NODE_PATH` plus a musl smoke lane), `deno upgrade pr`/`--branch`, `deno compile` with `DENORT_BIN`, and kiro-cli started outside a prefix login shell.
  - Verify that each section names its runs or evidence.

## Workflow follow-up

- At archive, sync the deltas into the living `smoke-checks` and `dev-util-kiro-cli-bin-seed` specs, and create `dev-lang-deno-bin-seed`.
- Remove the musl spike image if it isn't wanted: `docker rmi gentoo/stage3:musl`.
