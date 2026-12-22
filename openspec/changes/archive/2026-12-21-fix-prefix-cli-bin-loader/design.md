# Design

## Context

See proposal.md (Why) for the failures and the spike results. The constraints that shape the design are:

- **Overlay ebuilds.** The overlay is the separate repo `mndz-overlay`, and its commits are GPG-signed.
  - Today `deno-bin-2.9.8.ebuild` runs `./deno completions …` in `src_compile` when a completion flag is on.
  - `kiro-cli-bin-3.8.1.ebuild` installs only `bin/kiro-cli`.
  - `grok-bot-bin-1.14.0` and `kiro-ide-bin-1.7.61` carry the inline scan from `fix-prefix-electron-bin` D1.
  - The overlay already has one eclass, `mndz-cargo.eclass`, so gencache and md5-cache already handle overlay eclasses.
- **Template copy.** GitMv copies the newest ebuild into the next PV and drops any revision (`update-apply`), so `-r1` content becomes the template.
- **Smoke harness.**
  - Every check command runs with the environment of a login shell: native runs source `/etc/profile`, and prefix runs go through `mndz-prefix-env` (`bash -l`). So an env.d variable reaches checks in both run types.
  - An env.d value wins over a `NAME=VALUE` passed through `mndz-prefix-env`.
  - Checks run in order in one container, as user `smoke`, with home `/home/smoke`.
  - Checks are static. A check that must differ between native and prefix runs branches on `ccEprefix`, as kiro-ide's `policy` check does.
- **Spike facts (2026-12-21)** that the decisions depend on. The scripts are under the session scratchpad and are summarised in wiki handoff §4.1.
  - **`extract-runtime` exit status.** `kiro-cli _ extract-runtime --dir D` exits `0` even when it fails, for example on a read-only HOME.
  - **What extraction writes.** It writes `D/<PV>-<hash>/` (with `.complete`) and `D/<PV>-<hash>.lock`, and records no absolute paths.
  - **The marker kiro-cli checks.** At runtime kiro-cli trusts `.complete` and does not hash the files.
  - **Lock modes under Portage.** Unprivileged prefix Portage cannot merge a directory that is mode 0555 in the image. Locking in `pkg_postinst` and unlocking in `pkg_preinst`/`pkg_prerm` was clean through merge, upgrade, reinstall and unmerge.
  - **What to lock.** Locking only the version tree, with the parent left writable, lets kiro-cli rename it aside and strand it. The parent must be locked too.
  - **The V3 `ldd` gate.** kiro-cli allows V3 only when `ldd --version` from `PATH` reports glibc 2.28 or later. A prefix login shell puts the prefix's `ldd` first.

## Goals / Non-Goals

**Goals:**

- One implementation of the loader scan, shared by the four prebuilt packages and parameterised by directory and phase.
- A build in a prefix never runs a binary that still names the host loader.
- Every guard is visible to smoke in both run types: the loader, the env.d settings, and the modes.

**Non-Goals:**

- Changing native behaviour beyond what the specs list. The only native changes are deno's env.d file and kiro-cli's installed runtime.
- Moving prefix-specific logic other than the loader scan into the eclass. The lock and the env.d files stay in their packages.
- A way to make a check exist only in prefix runs. Checks branch on `ccEprefix` instead.

## Decisions

### D1. `mndz-prefix-loader.eclass`

The eclass adds `BDEPEND="prefix? ( dev-util/patchelf )"` and exports no phases. It provides one function:

```bash
# mndz-prefix-loader_set <dir> [skip-basename...]
mndz-prefix-loader_set() {
	use prefix || return 0
	local dir=${1:?} interp f s; shift
	interp=$(patchelf --print-interpreter "${EPREFIX}/bin/bash") || die
	while IFS= read -r -d '' f; do
		for s; do [[ ${f##*/} == "${s}" ]] && continue 2; done
		patchelf --print-interpreter "${f}" &>/dev/null || continue
		patchelf --set-interpreter "${interp}" "${f}" || die "patchelf ${f}"
		einfo "interpreter set: ${f#"${ED}"}"
	done < <(find "${dir}" -type f -perm -u+x -print0)
}
```

- **The comment moves into the eclass.** It explains why the prefix needs this: an older host's loader has too old a glibc. It also explains why `chrome-sandbox` is passed as a skip: it needs only glibc 2.4, and it may be made setuid root, so it must not trust a loader the prefix owner can replace.
- **Calls in each package:**
  - grok-bot: `mndz-prefix-loader_set "${ED}/opt/Grok Bot" chrome-sandbox`
  - kiro-ide: `mndz-prefix-loader_set "${ED}/usr/share/kiro" chrome-sandbox`
  - deno: `mndz-prefix-loader_set "${S}"`
  - kiro-cli: `mndz-prefix-loader_set "${S}/bin"`, then `mndz-prefix-loader_set "${ED}/usr/lib/kiro-cli"`
- **The Electron pair produces the same images.** Their `-r1` files drop the inline block and their own patchelf BDEPEND, and their installed images are byte-identical, so their seed specs do not change.
- **Accepted cost.** A later eclass edit changes `_eclasses_` for all four, and gencache re-caches them.
- **Alternatives rejected:**
  - Inline copies: four copies of the logic and its comment.
  - Eclass for the new pair only: two implementations, which would never converge, because GitMv never edits content.

### D2. deno-bin-2.9.8-r1

- **Loader.** `inherit mndz-prefix-loader shell-completion`. `src_prepare` runs `default`, then `mndz-prefix-loader_set "${S}"`, before `src_compile` runs `./deno completions`.
- **Update notice.** `newenvd - 50deno-bin <<<'DENO_NO_UPDATE_CHECK=1'` in every build, the same setting ::gentoo uses.
- **Upgrade guard.** `use prefix && fperms 0555 /usr/bin/deno`. A file mode merges fine under unprivileged Portage; only directory modes failed in the spike.
- **Prefix elog.** It names `deno compile` with `DENORT_BIN`, and `deno upgrade pr`/`--branch`.
- **Alternatives rejected:**
  - Patching in `src_install`: completions then break in a prefix.
  - An `exec ld.so` wrapper: `Deno.execPath()` and `/proc/self/exe` would point at `ld.so`.

### D3. kiro-cli-bin-3.8.1-r1 install flow

`inherit mndz-prefix-loader`.

1. **`src_prepare`:** `default`, then `mndz-prefix-loader_set "${S}/bin"`. This patches kiro-cli itself, so the next step can run it in a prefix.
2. **`src_install`:**
   - `doexe bin/kiro-cli`.
   - With `use elibc_glibc`:
     - Run `HOME="${T}/home" TMPDIR="${T}" KIRO_NO_AUTO_UPDATE=1 "${S}/bin/kiro-cli" _ extract-runtime --dir "${ED}/usr/lib/kiro-cli"`.
     - `[[ -f $(echo "${ED}"/usr/lib/kiro-cli/"${PV}"-*/.complete) ]] || die`. The check is needed because the exit status lies.
     - Remove `"${ED}"/usr/lib/kiro-cli/*.lock`; it is not needed at runtime.
     - Then `mndz-prefix-loader_set "${ED}/usr/lib/kiro-cli"`. It patches `node` and `bun`; `rg` is static, and the 0644 `.so`/`.node` files are skipped.
   - With `use prefix`: `newenvd - 50kiro-cli <<<'KIRO_NO_AUTO_UPDATE=1'`.
3. **`QA_PREBUILT`** becomes `usr/bin/kiro-cli usr/lib/kiro-cli/*`.

- **`bun` gets patched too.** It runs on the host loader, but patching it keeps every runtime executable on one loader, and the scan does it without a special case.
- **Alternatives rejected:**
  - `KIRO_KAS_NODE_PATH` set to the prefix's nodejs: a large build, a node major the bundle wasn't built for, and bun/KAS still extracted into home.
  - Running the build through the prefix `ld.so` explicitly: loader logic outside the eclass.

### D4. Prefix runtime lock

Only with `use prefix && use elibc_glibc`:

```bash
_kiro_cli_runtime_unlock() {
	[[ -d ${EROOT}/usr/lib/kiro-cli ]] || return 0
	find "${EROOT}/usr/lib/kiro-cli" -type d -exec chmod u+w {} + || die
}
pkg_preinst() { _kiro_cli_runtime_unlock; }
pkg_prerm()   { _kiro_cli_runtime_unlock; }
pkg_postinst() {
	find "${EROOT}/usr/lib/kiro-cli" -type d -exec chmod 0555 {} + || die
	# …elogs (D5)
}
```

The image keeps normal directory modes, so Portage can move files into the directories. Both `pkg_preinst` and `pkg_prerm` unlock: a reinstall moves files into the existing directory, and the old instance's `pkg_prerm` runs before its files are removed.

**Alternatives rejected:**
- 0555 set in `src_install`: the merge fails partway, the directories left behind block every later emerge, and nothing is registered.
- Locking only `<PV>-<hash>`: kiro-cli renames it aside and leaves 446 MB it cannot delete.

### D5. Elogs

`pkg_postinst` keeps the existing `app.disableAutoupdates` line, then adds:

- **Every build:** "An older `~/.local/share/kiro-cli/runtime` (and `node`, `kas`) can be deleted."
- **Prefix:**
  - "Start kiro-cli from a prefix login shell (`startprefix`); otherwise the host `ldd` makes it fall back to V2 and `KIRO_NO_AUTO_UPDATE` is unset."
  - "`kiro-cli update` and `kiro-cli _ extract-runtime` install files that use the host loader; re-emerge to repair."
- **`elibc_musl`:** "kiro-cli's bundled runtimes are glibc-only: interactive chat and V3 do not work. Use `kiro-cli chat --no-interactive` or `kiro-cli acp --agent-engine v2` (set `acp.agentEngine v2` for ACP clients)."

### D6. Smoke definitions

The definitions are in `src/Smoke/Definitions.hs`. They use the existing check DSL, and the specs give the expectations.

**deno-bin** moves out of the floor group into `denoBinDef`. Checks, in order:

| Check | Runs | Passes when |
|---|---|---|
| `version` | as before | as before |
| `eval` | `deno eval 'console.log(Deno.version.deno)'` | exit `0`, and output contains `{PV}` |
| `update-check` | `shell "printenv DENO_NO_UPDATE_CHECK"` | exit `0`, and the first line is `1` |
| `upgrade-guard` | `shell "stat -c %a \"${EPREFIX}/usr/bin/deno\""` | the first line is `555` when `ccEprefix` is non-empty, otherwise `755` |

`sdPackageUse = ["dev-lang/deno-bin bash-completion"]`.

**kiro-cli-bin** becomes `kiroCliDef`. Checks, in order:

| Check | Runs | Passes when |
|---|---|---|
| `version` | as before | as before |
| `runtime-loads` | `shell` that globs `"${EPREFIX}"/usr/lib/kiro-cli/*-*/node`, fails unless there is exactly one match, then runs it with `LD_TRACE_LOADED_OBJECTS=1` | exit `0`, and no `not found` |
| `v3-acp` | `shell` script below | output contains both `"id":1,"result"` and `"id":2,"result"`; no exit-status expectation |
| `no-home` | `shell "test ! -e ~/.local/share/kiro-cli/runtime && test ! -e ~/.local/share/kiro-cli/node"` | exit `0` |
| `auto-update` | `shell "printenv KIRO_NO_AUTO_UPDATE"` | prefix: exit `0`, first line `1`; native: exit `1` with no output |
| `runtime-lock` | `shell` that runs `stat -c %a` on the parent and on the single runtime directory | both are `555` in a prefix and `755` natively |

**The `v3-acp` script.** It runs `kiro-cli acp --agent-engine v3` with `KIRO_API_KEY=smoke-placeholder` and `KIRO_NO_AUTO_UPDATE=1`, both set inside the script. Through a FIFO it writes `initialize`, then `session/new` with `{"cwd":"$HOME","mcpServers":[]}`. It polls the output for `"id":2,` for at most 90 s, then closes stdin and kills the process. Its `timeoutAfter` is 120 s.

**Why the exit status is ignored.** It was `0` in a prefix and `143` natively after the kill.

**Why it runs offline.** GetProfile retries take about 13 s before KAS starts. The placeholder key never reaches a network, because checks are offline.

**Tests.** `test/Test/SmokeDefinitions.hs` covers both definitions with native and prefix `CheckCtx`:
- order and names;
- each expectation's pass and fail cases (the spec scenarios);
- no check declares network;
- the `v3-acp` script contains no real credential.

## Risks / Trade-offs

- **[`extract-runtime` is a hidden `_` subcommand and could change upstream.]** → The `.complete` check stops the build. `runtime-loads`, `v3-acp` and `no-home` fail a gate whose layout moved, so a bad PV is held, not published.
- **[The `-r1` merge runs `extract-runtime` under Portage's network-sandbox and HOME, which the spikes did not test.]** → `HOME` and `TMPDIR` point at `${T}`. The extraction works with `--network none`. Smoke both types before any push (tasks group 5).
- **[V3's `v3-acp` depends on kiro-cli's offline behaviour, such as GetProfile retries, which a later PV may lengthen.]** → The 90 s poll is well above the 14 s observed. A timeout shows up as a named `v3-acp` failure.
- **[The lock and the 0555 binary are not a security boundary; the owner can `chmod u+w`.]** → Documented in the elogs. Smoke checks the shipped state only.
- **[The `pkg_preinst`/`pkg_prerm` unlock also opens directories under `/usr/lib/kiro-cli` that Portage does not own.]** → Harmless: only stray kiro-cli directories can be there, and the unlock only adds `u+w`.
- **[An old installed kiro-cli without `pkg_prerm` (3.8.1) upgrades to the `-r1`.]** → Nothing is locked before the `-r1`, so the old instance needs no unlock.
- **[Install size grows by about 446 MB on glibc.]** → It replaces the same per-user copy in home, and the elog says the old copy can be deleted.
- **[Electron pair regression from switching to the eclass.]** → Their images must be byte-identical (tasks 3.3 and 3.5), and their existing `loads`, `policy` and `fonts` checks run in group 5.

## Migration Plan

1. **Manager.** Change the definitions and tests, then run `just check`. This can land before the overlay. Until the `-r1` ebuilds exist, the new kiro-cli and deno checks fail, which is intended: an `update` of 3.8.1 or 2.9.8 alone is not planned.
2. **Overlay.** Add the eclass and the four `-r1` revisions, then run gencache. Commit each package signed, after the operator confirms.
3. **Smoke.** Run `smoke --type all` for the four packages, then push the overlay.
4. **Update.** Run `update deno-bin kiro-cli-bin`. It regenerates 2.9.9+ and 3.10.3+ from the templates, gates them and publishes them. The held 2026-12-15 entries are not resumed.
5. **Rollback.** Revert the overlay commits; the manager checks are harmless with the old ebuilds held. A prefix user who installed a locked runtime unmerges normally through `pkg_prerm`.
