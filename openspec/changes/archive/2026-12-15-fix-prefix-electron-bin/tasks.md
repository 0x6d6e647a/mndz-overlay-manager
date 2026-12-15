# Tasks

## 1. Manager: smoke checks for grok-bot-bin and kiro-ide-bin

- [x] 1.1 In `src/Smoke/Definitions.hs`, give `dev-util/grok-bot-bin` the `loads` and `fonts` checks from design D5, after `files`. `loads` sets `LD_TRACE_LOADED_OBJECTS=1` inside a `shell` script on `"${EPREFIX}/opt/Grok Bot/grok-bot"` and expects exit 0 and no `not found`. `fonts` runs `grok-bot --version` and expects `Missing X server` and no `Fontconfig error`. Keep the `withUse` lines unchanged. Verify that the definition lists `files`, `loads`, `fonts`, that none declares network, and that `loads` sets no command environment pairs.
- [x] 1.2 Give `dev-util/kiro-ide-bin` the `policy` and `fonts` checks from D5, after `version`, and add `dev-debug/strace` to `sdExtraAtoms`.
  - `policy` runs `strace -f -ff -qq -e trace=%file -e signal=none` on `kiro --list-extensions`, keeps its exit status, and prints the trace lines that name `/etc/kiro/`.
  - Its expectation is a host function over `ccEprefix`: exit 0; an `openat(` line for `"<eprefix>/etc/kiro/policy.json"` ending in `= <fd>`; and, when `ccEprefix` is non-empty, no `"/etc/kiro/` line.
  - `fonts` runs `kiro --verbose` with the same expectation as grok-bot's.
  - Verify that the definition lists `version`, `policy`, `fonts`, that it is offline, and that its extra atoms are exactly `dev-debug/strace`.
- [x] 1.3 Cover both definitions in `test/Test/SmokeDefinitions.hs`, adding a runner with a prefix `CheckCtx` (`ccEprefix = "/home/prefix/gentoo"`) beside `ctxFor`. Verify with `just coverage SmokeDefinitions`.
  - grok-bot passes with a clean trace and the display error; only `loads` fails on `version 'GLIBC_2.25' not found` or `=> not found`; only `fonts` fails on `Fontconfig error` or without `Missing X server`; the `loads` script names `/opt/Grok Bot/grok-bot` through `$EPREFIX`.
  - kiro passes natively when the trace opens `/etc/kiro/policy.json`, and passes in prefix when it opens `/home/prefix/gentoo/etc/kiro/policy.json`. Only `policy` fails when the prefix trace also names `"/etc/kiro/`, when the open returns `-1 ENOENT`, or when the command exits non-zero. `fonts` behaves as for grok-bot. The existing first-line `version` test still passes.
- [x] 1.4 Confirm that README and CONTRIBUTING describe neither package nor per-package smoke checks (`grep -n -i 'grok-bot\|kiro-ide' README.md CONTRIBUTING.md`). Verify that there are no matches, so no project doc changes.
- [x] 1.5 Run `openspec validate fix-prefix-electron-bin --strict` and `just check`. Verify that `just check` passes and that validation reports the change valid with no findings (as at planning, 2026-12-14). The MODIFIED requirement "USE flags and runtime dependencies" keeps its living description unchanged (552 characters); its prefix behaviour is in a new scenario.

- [x] 1.6 Exempt `/etc/kiro/managed-settings.json` from the prefix `policy` rule (found by 4.1's run `20261215T001606-0800-2017705.7082`, decided 2026-12-15). A prefix trace that also tries the host's `managed-settings.json` passes; any other `"/etc/kiro/` line still fails. Add both cases to `test/Test/SmokeDefinitions.hs`. Verify with `just coverage SmokeDefinitions`, `openspec validate fix-prefix-electron-bin --strict` and `just check`.

## 2. Overlay: dev-util/grok-bot-bin 1.6.0-r1

Complete groups 2 to 5 in the sibling `mndz-overlay` repository unless a task names the manager.

- [x] 2.1 Add `files/grok-bot-prefix` (design D2): `#!/bin/sh`, a comment with no absolute path, `export FONTCONFIG_PATH="/etc/fonts${FONTCONFIG_PATH:+:${FONTCONFIG_PATH}}"`, and `exec "/opt/Grok Bot/grok-bot" "$@"`. Verify with `sh -n` and `shellcheck`, and verify that passing a copy through `hprefixify`'s `sed` expressions with `EPREFIX=/home/prefix/gentoo` prefixes exactly the shebang, the fonts directory and the target.
- [x] 2.2 Rename `grok-bot-bin-1.6.0.ebuild` to `grok-bot-bin-1.6.0-r1.ebuild` and edit it:
  - `inherit prefix unpacker xdg`, and `BDEPEND="prefix? ( dev-util/patchelf )"`.
  - `QA_PREBUILT="opt/Grok*"`, with the comment rewritten to say the glob avoids the space (D4).
  - The D2 link branch replaces `dosym`. The D1 scan runs over `/opt/Grok Bot` after the `fperms` calls.
  - The AppArmor profile is copied to `${T}` and run through `sed`, a `grep -qF` dies if the prefixed attachment is missing, then `newins` (D4).
  - Verify with `grep -n 'dosym\|QA_PREBUILT\|patchelf\|apparmor' dev-util/grok-bot-bin/*.ebuild` that only `-r1` exists and holds the new forms.
- [x] 2.3 Regenerate the Manifest and md5-cache (`just run gencache grok-bot-bin` from the manager, on the operator's TTY). Verify that the diff touches only `dev-util/grok-bot-bin` and its md5-cache entry, and that the Manifest `DIST` lines are unchanged.
- [x] 2.4 Verify the native output: an `ebuild … install` of `-r1` with an empty `EPREFIX` produces the same image as 1.6.0, except that `/usr/bin/grok-bot` is a relative link to the same file. With `USE=apparmor` the profile is identical. The build log has no `Bot/.*: No such file or directory`.
- [x] 2.5 Commit `dev-util/grok-bot-bin: 1.6.0-r1` (signed) after the operator confirms. Verify with `git log --show-signature -1`.

## 3. Overlay: dev-util/kiro-ide-bin 1.6.8-r1

- [x] 3.1 Add `files/kiro-prefix`: the same as 2.1, with `exec /usr/share/kiro/bin/kiro "$@"`. Verify with `sh -n`, `shellcheck`, and the same `hprefixify` check.
- [x] 3.2 Rename `kiro-ide-bin-1.6.8.ebuild` to `kiro-ide-bin-1.6.8-r1.ebuild` and edit it:
  - `inherit desktop prefix`, and `BDEPEND="prefix? ( dev-util/patchelf )"`.
  - The D3 guard and prefix `sed` at the end of `src_prepare`.
  - The D2 link branch replaces `dosym`, and the D1 scan runs over `/usr/share/kiro` after `fperms`.
  - `Exec=${EPREFIX}/usr/bin/kiro --ozone-platform-hint=auto %F` (D4).
  - Verify with `grep -n 'dosym\|Exec=\|patchelf\|policy.json' dev-util/kiro-ide-bin/*.ebuild` that only `-r1` exists and holds the new forms.
- [x] 3.3 Verify the guard both ways on the 1.6.8 tarball unpacked in a scratch directory (never in the overlay):
  - It passes on the upstream tree.
  - It dies, naming the mismatch, after adding a third file that contains the literal, and after removing the literal from `cliProcessMain.js`.
  - With `EPREFIX=/home/prefix/gentoo`, the `sed` leaves no unprefixed literal, and `product.json`'s checksummed files are byte-identical to upstream.
- [x] 3.4 Regenerate the Manifest and md5-cache (`just run gencache kiro-ide-bin`, on the operator's TTY). Verify the same diff and `DIST` conditions as 2.3.
- [x] 3.5 Verify the native output: an `ebuild … install` of `-r1` with an empty `EPREFIX` produces the same image as 1.6.8, except for the relative `/usr/bin/kiro` link. The desktop entry and both JavaScript files are byte-identical.
- [x] 3.6 Commit `dev-util/kiro-ide-bin: 1.6.8-r1` (signed) after the operator confirms. Verify the signature.

## 4. Smoke both types and push

- [x] 4.1 Run `just run smoke --type all grok-bot-bin kiro-ide-bin` in the manager after the operator confirms. Verify that all four runs pass, including `loads`, `policy` and `fonts`. Also verify that the prefix build logs show `interpreter set:` for each package's main binary and `chrome_crashpad_handler`, and none for `chrome-sandbox`. If a prefix `fonts` or `policy` check fails with the fix in place, record its output in the wiki handoff and stop before 4.3 (design risks).
  - First run `20261215T001606-0800-2017705.7082`: grok-bot-bin passed both types and kiro-ide-bin passed natively; kiro's prefix `policy` failed on the host's `managed-settings.json` (wiki handoff 4.2.2), which led to 1.6. After 1.6, rerun `just run smoke --type all kiro-ide-bin` and verify both runs pass.
  - Rerun `20261215T003634-0800-2130534.0c9c` after 1.6: kiro-ide-bin passes `version`, `policy` and `fonts` in both types; its prefix trace opens `/home/prefix/gentoo/etc/kiro/policy.json` (= 24) and names no host path other than `managed-settings.json`. With the first run's grok-bot-bin results, all four runs pass.
- [x] 4.2 Smoke keeps neither its containers nor the package under test's binary package, so (decided 2026-12-15) install both `-r1` ebuilds with `ebuild … install` in a throwaway container from the prefix image, set up as a prefix run is, and from the image directory verify that each wrapper's shebang, fonts directory and target begin with `/home/prefix/gentoo` exactly once, and that kiro's desktop entry runs `/home/prefix/gentoo/usr/bin/kiro`.
  - Done 2026-12-15 with the overlay at `0eb84da`, the managed tree, the prefix binpkgs (patchelf 0.18.0) and host distfiles, all read-only, with no network: each wrapper names `/home/prefix/gentoo` once on its shebang, fonts and target lines; `Exec=/home/prefix/gentoo/usr/bin/kiro --ozone-platform-hint=auto %F`. The main binaries and `chrome_crashpad_handler` name `/home/prefix/gentoo/lib64/ld-linux-x86-64.so.2`; `chrome-sandbox` keeps `/lib64/ld-linux-x86-64.so.2`; the AppArmor profile (`USE=apparmor`) attaches to `/home/prefix/gentoo/opt/Grok Bot/grok-bot`.
- [x] 4.3 Push the overlay after the operator confirms. Verify that the overlay branch matches its upstream.
  - Pushed 2026-12-15 (`2679da2..0eb84da`); `HEAD` and `origin/master` are both `0eb84da`.

## 5. Publish

- [x] 5.1 Run `just run update grok-bot-bin kiro-ide-bin` on the operator's TTY after they confirm. Do not resume the held 2026-12-13 entries. Verify that grok-bot-bin 1.11.1 and kiro-ide-bin 1.7.25 (or newer) are generated from the `-r1` templates (their ebuilds carry the patchelf scan and the wrapper branch), pass every native and prefix gate, and are published.
  - Update run `20261215T004835-0800-2197306.2f2b` (2026-12-15) published `ad62e2c dev-util/grok-bot-bin: 1.11.3` (upstream moved past 1.11.1) and `e3d0dbc dev-util/kiro-ide-bin: 1.7.25`, both signed GitMv renames of the `-r1` templates (grok-bot's only diff is `GROK_BOT_COMMIT`; kiro's ebuild is byte-identical). All four gates passed every check; both prefix builds logged `interpreter set:` for the main binary and `chrome_crashpad_handler` only; kiro 1.7.25 passed the policy guard and its prefix trace opens `/home/prefix/gentoo/etc/kiro/policy.json`. GitHub `master` is `e3d0dbc`. The superseded held entries for these packages (runs of 2026-12-11 to 12-13) were not resumed and remain on disk.
- [x] 5.2 Update the wiki handoff `package-failure-prefix-smoke-handoff.md`:
  - Mark 4.2 resolved for grok-bot-bin and kiro-ide-bin with the run ids from 4.1 and 5.1.
  - Note in 4.1 that the D1 pattern has shipped and is ready for deno-bin and kiro-cli-bin.
  - Adjust section 5 and add the `update` to section 8.
  - Verify that sections 4.2, 5 and 8 name the runs.

## Workflow follow-up

- At archive, sync the deltas into the living `dev-util-grok-bot-bin-seed`, `dev-util-kiro-ide-bin-seed` and `smoke-checks` specs.
- deno-bin and kiro-cli-bin (handoff 4.1) reuse D1 in their own change. ralph-tui's `dosym` stays with DR-4.
