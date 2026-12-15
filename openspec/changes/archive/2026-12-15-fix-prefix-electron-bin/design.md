# Design

## Context

See proposal.md for the motivation. The facts that shape the approach (evidence in wiki handoff `package-failure-prefix-smoke-handoff.md`, section 4.2.1):

- **Templates.** GitMv renames the newest local ebuild, revision included, to the new PV (`publishGitMv`, `newEbuildFileName`; `selectHighestNonLive` orders by PV, then revision). So `grok-bot-bin-1.6.0-r1` becomes the next 1.11.1 and `kiro-ide-bin-1.6.8-r1` the next 1.7.25. The held 2026-12-13 entries are renames of the defective ebuilds.
- **Binaries.** Each tree has three ELF files with an interpreter: the main binary, `chrome_crashpad_handler` and `chrome-sandbox`. The rest are static or are libraries loaded into the process. The main binaries need `GLIBC_2.18` (weak), `GLIBC_2.23` and `GLIBC_2.25`. `chrome-sandbox` needs only glibc 2.4.
- **Gentoo precedent.** `dev-lang/rust-bin` adds `BDEPEND="prefix? ( dev-util/patchelf )"`, reads the interpreter from `${EPREFIX}/bin/bash`, and patches every ELF that has an interpreter. `dev-lisp/sbcl` does the same under `use prefix`. `prefix` is in `IUSE_IMPLICIT`, masked in `base`, and forced by `features/prefix`, which both the RAP and the rpath profiles inherit.
- **Kiro policy.** Kiro 1.6.8 and 1.7.25 each hardcode `"/etc/kiro/policy.json"` once in `resources/app/out/mainImpl.js` (the main process) and once in `resources/app/out/vs/code/node/cliProcessMain.js` (the CLI), and in no other file of the tree. Neither file is in `product.json`'s `checksums`. `kiro --list-extensions` opens the policy headless, while `kiro --version` does not. The main process needs a display before it reads the policy.
- **Fontconfig.** Electron bundles fontconfig (no `libfontconfig` NEEDED), compiled for `/etc/fonts`, and honours `FONTCONFIG_PATH`. In host emulation (host `/etc/fonts` hidden), `grok-bot --version` and `kiro --verbose` print `Fontconfig error: Cannot load default config file` before `Missing X server or $DISPLAY`. Prepending a fontconfig 2.18.4 config directory clears the error. The prefix image has fontconfig 2.18.4.
- **Smoke harness.** In a prefix run, `resolveCommand` puts an absolute `argv[0]` under `EPREFIX` and exports `EPREFIX`. The command's environment pairs go to `mndz-prefix-env`, which sets them on the prefix's login `bash`, not on the command itself. Docker's default seccomp allows `ptrace` of a child for an unprivileged user (verified with strace as uid 1000 in the native image).

## Goals / Non-Goals

**Goals:**

- Both packages install and start in a RAP prefix on an old host, and the fixes live in the templates the updater copies.
- Each fix is proven by a smoke check that fails without it in prefix runs and passes in native runs.
- `use prefix` gates only behaviour that differs in a prefix. Edits that change nothing natively stay unconditional.

**Non-Goals:**

- A GUI start in smoke (a display, the session bus, the renderer sandbox).
- Guarding upstream paths other than the policy path, such as `managed-settings.json` or the AppArmor profile's other rules.
- Making the patchelf scan an eclass.

## Decisions

### D1. Loader: an inline patchelf scan under `use prefix`

After the tree is copied into `${ED}` (and after the `fperms` calls), each ebuild runs:

```bash
if use prefix; then
	local interp f
	interp=$(patchelf --print-interpreter "${EPREFIX}/bin/bash") || die
	while IFS= read -r -d '' f; do
		[[ ${f##*/} == chrome-sandbox ]] && continue
		patchelf --print-interpreter "${f}" &>/dev/null || continue
		patchelf --set-interpreter "${interp}" "${f}" || die "patchelf ${f}"
		einfo "interpreter set: ${f#"${ED}"}"
	done < <(find "${ED}@TREE@" -type f -perm -u+x -print0)
fi
```

`@TREE@` is `/opt/Grok Bot` or `/usr/share/kiro`. A comment says why `chrome-sandbox` is skipped: it needs only glibc 2.4, and an operator may make it setuid root, which must not trust a loader the prefix owner can replace. Reading the interpreter from the prefix's `bash` works on arm64 too, and in an rpath prefix it sets the host loader, which the binary already names. Scanning, rather than listing files, covers a helper a later upstream release adds. deno-bin and kiro-cli-bin will copy this block later.

Alternatives: an overlay eclass (one copy, but every edit changes the cache of every user, so it waits until four packages use it), and a hardcoded `${EPREFIX}/lib64/ld-linux-x86-64.so.2` with a fixed file list (amd64 only, and misses new helpers).

### D2. Command link: `dosym -r` natively, a fontconfig wrapper in a prefix

```bash
if use prefix; then
	cp "${FILESDIR}/grok-bot-prefix" "${T}/grok-bot" || die
	hprefixify "${T}/grok-bot"
	dobin "${T}/grok-bot"
else
	dosym -r "/opt/Grok Bot/grok-bot" /usr/bin/grok-bot
fi
```

`files/grok-bot-prefix` is written with native paths, and `hprefixify` (`inherit prefix`) adds `EPREFIX` to the shebang, the fonts directory and the target:

```sh
#!/bin/sh
# Electron bundles a fontconfig that reads the host's fonts directory.
export FONTCONFIG_PATH="/etc/fonts${FONTCONFIG_PATH:+:${FONTCONFIG_PATH}}"
exec "/opt/Grok Bot/grok-bot" "$@"
```

The comment must not name another absolute path, because `hprefixify` would rewrite it. kiro gets `files/kiro-prefix`, which `exec`s `/usr/share/kiro/bin/kiro`. Prepending keeps a caller's own `FONTCONFIG_PATH`, and fontconfig still falls back to its compiled-in `/etc/fonts`. A static file can be checked with `sh -n` and `shellcheck`, as in `fix-prefix-launcher-paths` D1. The desktop entries need no change: grok-bot's upstream entry runs `grok-bot` through `PATH`, and kiro's runs `${EPREFIX}/usr/bin/kiro` (D4).

Alternatives:
- *A wrapper in every build.* Native gains nothing and loses its symlink.
- *A prefix-wide `env.d` entry.* It also affects host programs run from a prefix shell, and it needs `env-update` and a new login.
- *`make_wrapper`.* It can set only `LD_LIBRARY_PATH`.

### D3. Kiro policy path: guard in every build, rewrite in a prefix

At the end of `src_prepare`, on the unpacked tree:

1. List every file containing the literal `"/etc/kiro/policy.json"` (`grep -rlF`). Die unless the list is exactly `resources/app/out/mainImpl.js` and `resources/app/out/vs/code/node/cliProcessMain.js`, and each holds exactly one occurrence (`grep -oF … | wc -l`). Name the mismatch.
2. Under `use prefix`, run `sed` on those two files to replace the literal with `"${EPREFIX}/etc/kiro/policy.json"`, using `|` as the delimiter. Then die if any file still contains the unprefixed literal.

The guard runs natively too: if upstream moves the path, the native `UpdateMode none` stops working the same way. Doing it in `src_prepare` makes a mismatch a build failure, so smoke fails at stage `build` and `update` holds the bump. `install` is unchanged.

Alternatives: guard only under `use prefix` (a native policy that stops working goes unnoticed), and run `sed` on every file that contains the literal (could silently edit a checksummed file, which triggers Kiro's "installation is corrupt" warning).

### D4. Path-only edits stay unconditional

- kiro's desktop heredoc writes `Exec=${EPREFIX}/usr/bin/kiro --ozone-platform-hint=auto %F`.
- grok-bot's AppArmor profile is copied to `${T}`. `sed` replaces `"/opt/Grok Bot/grok-bot"` with `"${EPREFIX}/opt/Grok Bot/grok-bot"`, a `grep -qF` of the result dies if the prefixed attachment is absent, and `newins` installs it. All of this stays under `use apparmor`.
- grok-bot `QA_PREBUILT="opt/Grok*"`, replacing the quoted pattern whose space broke Portage's regex expansion. Its comment changes to say that the glob avoids the space.

With an empty `EPREFIX`, the desktop entry and the profile are byte-identical to today's.

### D5. Smoke checks

All three checks are offline, use the default 60-second timeout, and are built from the existing DSL (`check`, `step`, `shell`, `argv`, `allOf`, `exitsWith`, `outputContains`, `outputLacks`).

- **`loads` (grok-bot-bin).** `shell "LD_TRACE_LOADED_OBJECTS=1 \"${EPREFIX}/opt/Grok Bot/grok-bot\""`, expecting `allOf [exitsWith 0, outputLacks "not found"]`.
  - The variable is set inside the script, not through the command's environment pairs, because in a prefix those reach the login `bash` (Context).
  - The script names the binary through `$EPREFIX`, because a `shell` script's paths are not rewritten.
  - A trace exits `0` even when libraries or versions are missing, so the output is the signal: both `=> not found` and `version 'GLIBC_x' not found` contain `not found`.
- **`policy` (kiro-ide-bin).** `dev-debug/strace` is added to `sdExtraAtoms`. The script runs, with `d` set to a scratch directory under the check user's home:

  ```sh
  strace -f -ff -qq -e trace=%file -e signal=none -o "$d/t" kiro --list-extensions >/dev/null
  ```

  - It keeps the command's exit status and prints every trace line that names a Kiro policy directory (`grep -hF 'etc/kiro/' "$d"/t.*`). The pattern has no leading slash because the test suite's audit flags absolute system paths in shell text; it matches the host's directory and the prefix's alike.
  - `-ff` writes one file per thread, so no call is split into `unfinished` and `resumed` lines.
  - The expectation is a small host function over `ccEprefix`. It requires exit `0` and a line containing `openat(` and `"<eprefix>/etc/kiro/policy.json"` that ends in `= <fd>`. When `ccEprefix` is non-empty, it also requires that no line contains `"/etc/kiro/` other than `"/etc/kiro/managed-settings.json"`.
  - *Revised 2026-12-15:* the first real prefix run (`20261215T001606-0800-2017705.7082`) showed the CLI also opening the host's `/etc/kiro/managed-settings.json` (ENOENT), natively and in prefix. That path is hardcoded in `cliProcessMain.js`, `sharedProcessMain.js` and the checksummed `extensionHostProcess.js`, and is out of scope (proposal non-goals). The rule names it as its one exception, so any other host path under `/etc/kiro` still fails the check.
- **`fonts` (both).**
  - grok-bot runs `argv ["grok-bot", "--version"]`, and kiro runs `argv ["kiro", "--verbose"]`. `--verbose` makes the CLI wait for the GUI and pass its output through.
  - The expectation is `allOf [outputContains "Missing X server", outputLacks "Fontconfig error"]`, with no exit status: grok-bot exits `1` and kiro exits `0`.
  - Neither run has a display, because the native exec and `mndz-prefix-env`'s `env -i` both leave `DISPLAY` unset.
  - The checks run the command, not the ELF, so a prefix run exercises the wrapper.

Check order: grok-bot-bin `files`, `loads`, `fonts`; kiro-ide-bin `version`, `policy`, `fonts`. Existing `withUse` lines are unchanged.

Alternatives:
- `ld.so --list` against a chosen loader. This tests the loader we pick, not the binary's own interpreter.
- Searching the installed JavaScript for the prefixed path. This repeats D3's guard and proves no read.
- Exit-status expectations for `fonts`. They differ between the two apps.

### D6. Revisions and order

- `grok-bot-bin-1.6.0.ebuild` becomes `-r1`, and `kiro-ide-bin-1.6.8.ebuild` becomes `-r1`: a rename of each current file plus the edits. Regenerate the Manifest and md5-cache; `DIST` lines are unchanged.
- Order:
  1. The manager's specs, checks and tests; `just check` passes.
  2. Overlay commits, signed, grok-bot-bin first.
  3. `just run smoke --type all grok-bot-bin kiro-ide-bin`. This tests 1.6.0-r1 and 1.6.8-r1, the overlay's versions.
  4. Push.
  5. `update grok-bot-bin kiro-ide-bin`, which regenerates 1.11.1 and 1.7.25 from the `-r1` templates and gates them. The held entries are not resumed.

## Risks / Trade-offs

- [The prefix `fonts` result was only emulated on the host] → Task 4.1 is the first real run. If it fails with the wrapper in place, record the output in the wiki handoff and stop before pushing. *Run `20261215T001606-0800-2017705.7082`: both prefix `fonts` checks passed.*
- [Host `/etc/kiro/managed-settings.json` is still read in a prefix] → Kiro applies a host administrator's managed settings, if any exist, to a prefix install. The package does not install that file in either root, and the checksummed extension host cannot be edited, so the `policy` check tolerates exactly that path (D5).
- [The `fonts` check relies on Chromium's `Missing X server` wording and its order after font setup] → A wording or order change makes the check fail visibly rather than pass falsely. Update the expected text when that happens.
- [The renderer sandbox is unusable for the check user in a container (no user namespaces), so Electron aborts before the display check] → The `fonts` check fails visibly. S2 reached the display check in the prefix container, and the containers run with `SYS_ADMIN`.
- [strace cannot trace in the prefix container, or does not build in the prefix] → The extra-atom install fails at stage `check` naming the atom, or the `policy` check fails. Record it and decide in the handoff. Do not weaken the check silently.
- [A later upstream release moves the policy path] → Builds fail as designed, and `update` holds the bump until the template is fixed.
- [patchelf damages a future Electron binary] → kiro's `version` check and grok-bot's `loads` check fail in prefix runs.
- [Native output changes] → Only the symlink becomes relative (same target; the seed specs allow it), plus the `QA_PREBUILT` fix. Everything else is byte-identical with an empty `EPREFIX`.
- [Extra cost] → strace on every kiro run (built once per binpkg volume in prefix) and two short headless Electron starts per package.

## Migration Plan

No migration. Native users rebuild the revisions and get the same files apart from the relative symlink. Prefix users get working binaries, launchers and policy. Rollback is reverting the overlay commits. The new checks then fail again in prefix runs, which is the true state.
