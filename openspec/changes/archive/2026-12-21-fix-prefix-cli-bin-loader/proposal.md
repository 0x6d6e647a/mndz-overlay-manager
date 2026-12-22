# Proposal

## Why

`update` holds `dev-lang/deno-bin` 2.9.9 and `dev-util/kiro-cli-bin` 3.10.3 because their prefix gates fail at `version` (run `20261215T072701-0800-2386534.f353`). Both upstream binaries name the host loader `/lib64/ld-linux-x86-64.so.2`, so on the CentOS 7 prefix host they run against glibc 2.17: deno needs `GLIBC_2.18`–`2.27` and kiro-cli needs `GLIBC_2.32`–`2.34`. Spikes run on 2026-12-21 settled the open questions from wiki handoff `package-failure-prefix-smoke-handoff.md` §4.1:

- **deno.** patchelf on deno 2.9.9 is safe. In the prefix image the patched binary passes `--version`, `eval`, `run`, `check`, `fmt`, `completions` and a Worker. A `deno compile` output, whose payload is in ELF sections, also runs after patchelf.
- **kiro-cli's V3 engine.** kiro-cli's default engine, V3 (KAS), runs a bundled `node` that kiro-cli extracts into the user's home; that node also uses the host loader. kiro-cli also refuses V3 when `ldd --version` on `PATH` reports glibc below 2.28, and then falls back to V2 without saying so. With the runtime installed by `kiro-cli _ extract-runtime` and only its `node` patched, V3 opens a session in the prefix, both on 3.8.1 and on 3.13.0.
- **Self-update.** kiro-cli auto-updates on `chat`/`acp` start and replaced the prefix binary with an unpatched one that cannot start. `KIRO_NO_AUTO_UPDATE` (any value) stops this. `deno upgrade` stops before downloading when the binary has mode 0555.
- **Runtime protection.** In a prefix the user owns `${EPREFIX}`, so kiro-cli can re-extract or prune its runtime and lose the patched node. A 0555 lock on the runtime tree, applied in `pkg_postinst`, prevents this and keeps Portage merge, upgrade and unmerge clean.

The updater copies the newest overlay ebuild as the template for the next PV, so the fixes go into overlay revisions. Four packages now use the same loader scan: grok-bot-bin and kiro-ide-bin from `fix-prefix-electron-bin`, plus these two. That meets that change's trigger for an overlay eclass.

## What Changes

- **New overlay eclass `mndz-prefix-loader`.**
  - Under `use prefix`, one function sets the interpreter of every ELF executable under a given directory to the prefix `bash`'s interpreter. It can skip named files, and it logs `interpreter set:` per file.
  - The eclass adds `BDEPEND="prefix? ( dev-util/patchelf )"`.
  - It replaces the inline scans in `dev-util/grok-bot-bin` and `dev-util/kiro-ide-bin`, each through a `-r1` on its current PV.
- **`dev-lang/deno-bin-2.9.8-r1`.**
  - **Prefix loader:** `deno` is patched in `src_prepare`, so `src_compile` can run `./deno completions` in a prefix.
  - **Update notice:** `DENO_NO_UPDATE_CHECK=1` goes into env.d in every build, as in ::gentoo.
  - **Prefix upgrade guard:** in a prefix the binary is installed with mode 0555.
  - **Prefix elog:** it says `deno compile` output uses the host loader and points at `DENORT_BIN`.
- **`dev-util/kiro-cli-bin-3.8.1-r1`.**
  - **Prefix loader:** `bin/kiro-cli` is patched in `src_prepare`.
  - **Runtime:** on glibc, kiro-cli's runtime is installed at `/usr/lib/kiro-cli/<PV>-<hash>/` with `kiro-cli _ extract-runtime`, so kiro-cli uses it instead of extracting into home. In a prefix its executables are patched.
  - **Prefix runtime lock:** the runtime tree is mode 0555 after `pkg_postinst`, and `pkg_preinst`/`pkg_prerm` unlock it.
  - **Prefix auto-update:** env.d sets `KIRO_NO_AUTO_UPDATE=1`.
  - **Elogs:** a prefix elog covers manual `kiro-cli update`, the V3 `ldd` gate and not running `extract-runtime`. A musl elog states that interactive chat and V3 do not work there. An elog on every build notes the obsolete home runtime.
  - **musl:** the musl install stays a single static binary.
- **New smoke checks.**
  - deno: an `eval` check, an `update-check` env check, and a prefix `upgrade-guard` mode check. Its runs enable `bash-completion`.
  - kiro-cli: `runtime-loads`, a V3 ACP handshake through kiro-cli (`v3-acp`), `no-home`, an `auto-update` env check, and a prefix `runtime-lock` check.
- **Rollout.** Smoke all four `-r1` revisions on both types, then run `update deno-bin kiro-cli-bin` so that 2.9.9+ and 3.10.3+ are generated from the new templates. The held 2026-12-15 entries are not resumed; their patches are pure GitMv renames of the old templates.

## Non-goals

- Making V3 or interactive chat work on musl profiles. That needs `net-libs/nodejs` plus `KIRO_KAS_NODE_PATH` and a musl smoke lane, which does not exist.
- Blocking manual `kiro-cli update`, or `deno upgrade pr N` / `--branch`. Both get an elog only.
- Fixing `deno compile` output, which is based on a downloaded `denort` that uses the host loader, beyond an elog.
- kiro-cli started outside a prefix login shell. It misses the env.d variables, and the host `ldd` sends it to V2.
- A security boundary against the prefix owner. The lock and the 0555 binary stop tools, not a user who runs `chmod`.
- Changes to update planning, template selection, GitMv, or the smoke harness and its check language.

## Capabilities

### New Capabilities

- `dev-lang-deno-bin-seed`: overlay package truth for `dev-lang/deno-bin`. It covers the prefix loader before the build runs deno, the update-notice setting, the prefix upgrade guard, and the prefix notes.

### Modified Capabilities

- `dev-util-kiro-cli-bin-seed`: the install gains the runtime under `/usr/lib/kiro-cli` on glibc and the prefix loader. The "no `KIRO_NO_AUTO_UPDATE`" rule becomes native-only. New requirements cover prefix auto-update, the runtime lock, and the musl and prefix notes.
- `smoke-checks`: deno-bin's definition gains `eval`, the env and guard checks, and `bash-completion`. kiro-cli-bin gains `runtime-loads`, `v3-acp`, `no-home`, and the env and lock checks.

`dev-util-grok-bot-bin-seed` and `dev-util-kiro-ide-bin-seed` keep their requirements. The eclass changes how the scan is written, not what it installs.

## Impact

- **Manager:**
  - `src/Smoke/Definitions.hs`: deno-bin leaves the floor group and gets its own definition. kiro-cli-bin gets its runtime, env and lock checks.
  - `test/Test/SmokeDefinitions.hs`.
  - No change to update, planning, the CLI, README or CONTRIBUTING.
- **Overlay** (`mndz-overlay`, separate repo, GPG-signed commits):
  - New `eclass/mndz-prefix-loader.eclass`.
  - Four `-r1` package commits with regenerated Manifest and md5-cache.
  - A later eclass edit re-caches all four packages.
- **Install size:** kiro-cli on glibc grows by about 446 MB, the runtime that each user previously extracted into home.
- **Smoke cost:**
  - deno runs pull in `app-shells/bash-completion`.
  - kiro-cli's `v3-acp` takes about 14 s offline, from GetProfile retries before KAS starts.
- **Wiki:** handoff `package-failure-prefix-smoke-handoff.md` §4.1 and §8 get the results. New handoffs cover musl V3, `deno upgrade pr`/`--branch`, and `deno compile`.
