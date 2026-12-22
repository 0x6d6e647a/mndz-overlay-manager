# Design

## Context

See `proposal.md` for why. The decisions below come from a decision drill on 2026-12-21 and 2026-12-22, backed by throwaway spikes. Nothing from those spikes was committed to any repository.

Upstream facts the design relies on:

- **The binary.** Claude Code ships as a Bun single-file ELF. It needs only libc, libm, libpthread, libdl and librt, with a glibc 2.17 floor. The musl build is dynamic against `ld-musl` and runs on `gentoo/stage3:musl`.
- **Bundled ripgrep.** The bundled ripgrep is the same binary re-executed with argv0 `rg`: ripgrep 14.1.1 with PCRE2 and SSSE3 SIMD, no AVX2. Claude's own code never passes `-P` or `--pcre2`.
- **CPU.** Disassembly of 6M sampled instructions shows legacy SSE in bulk (`movdqa` 31k against `vmovdqa` 4k), with SSSE3, SSE4.1, SSE4.2 and POPCNT throughout ordinary code. AVX2 and BMI2 appear only in dispatched spots. `::gentoo`'s AVX/AVX2 requirement is stricter than the binary needs.
- **CDN layout.** Each version publishes `<platform>/claude.zst` (about 131 MB for linux-x64), plus `manifest.zst.json` and its detached signature. The manifest's `platforms.<platform>.checksum` is the SHA-256 of `claude.zst`. Plain-text channel feeds are `claude-code-releases/latest` (about daily) and `/stable` (one to three bumps a week). GitHub release assets lag the CDN by about 3 h.
- **Signing key.** `31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE`: RSA 4096, created 2026-03-30, no expiry, no subkeys. It is published at the unversioned `https://downloads.claude.ai/keys/claude-code.asc` (Last-Modified 2026-04-01) and on keys.openpgp.org (without its user ID) and keyserver.ubuntu.com. There is no WKD.
- **Managed settings.** Claude reads them only from the host's `/etc/claude-code`; no variable relocates that path.
  - The `managed-settings.d/*.json` drop-in works with no `managed-settings.json` present.
  - A drop-in `env` with `DISABLE_UPDATES` and `DISABLE_INSTALLATION_CHECKS` makes `claude doctor` print `Auto-updates: disabled (set by env: DISABLE_UPDATES)` and `No installation issues found.`
  - With that drop-in, `claude update` prints "Updates are disabled by your administrator" and writes nothing.
  - The same drop-in `env` also applies `USE_BUILTIN_RIPGREP=0` (doctor's `Search:` line names the system `rg`) and `CLAUDE_CODE_CERT_STORE=system`. With the store set to `system`, an unrelated single-CA store fails TLS.
- **Without the guard.** The first interactive start downloads about 312 MB into `~/.local/share/claude/versions`, links `~/.local/bin/claude`, and sets `installMethod` in `~/.claude.json`.
- **ACP adapter.** claude-agent-acp 0.119.0 starts its CLI offline. `initialize` and `session/new` both answer in about 1 s with no login. strace shows `execve` of the configured CLI path, also when that path is a shell wrapper.
- **Namespace trick.** `unshare --user --map-root-user --mount` with a bind mount hides `${EPREFIX}/usr/bin/claude`. It works as the unprivileged user in both smoke images, which already run with `SYS_ADMIN` for bubblewrap.

Manager facts:

- **GitMv apply.** `GitMvAndManifest` renames the newest ebuild. bun-bin's compile pins already use an add-and-keep plan (`GitMvAddKeepPin`).
- **DepsAndAssets.** These packages already apply one unit per planned PV, then a gated prune unit (`GatePrune`, `pruneExtras`, `pruneCommitMessage`).
- **`outdated`.** It fetches the source of every non-DepsAndAssets package, including `Unsupported` ones. craft-fonts logs "no comparable tags after prefix strip" each run. An armored key would parse as a `Raw` version and log an incomparable-version warning.
- **Smoke.**
  - `smoke` tests every non-live ebuild, one run per GitMv ebuild with no label.
  - Overlay packages get testing keywords automatically.
  - Checks can declare network.
  - Every policy package needs a smoke definition, or `smoke` hard-fails.

## Goals / Non-Goals

**Goals:**

- Reuse the GitMv unit pipeline (md5-cache gate, dirty check, atom closure, `ebuild manifest`, egencache, smoke gate, signed commit, push) for channel units, and the existing prune unit for channel leftovers.
- Leave every package without channels exactly as it behaves now, apart from `Unsupported` packages no longer being fetched.
- Install one ebuild body that serves both channels, glibc and musl, both arches, and native and prefix, so a channel unit copies it unchanged.

**Non-Goals:**

- Channels for any package other than `dev-util/claude-code-bin`, or for DepsAndAssets.
- A smoke variant mechanism, or per-channel smoke labels.
- Making the policy source optional in the type. `Unsupported` keeps a source field it never fetches.

## Decisions

### Package name and coexistence

**`dev-util/claude-code-bin`, with a soft blocker `!dev-util/claude-code`.** The package is a prebuilt, and the name avoids colliding with `::gentoo`. The blocker exists because both install a `claude` command, and Claude's managed settings are one host-wide path.

- Alternative: `dev-util/claude-code`, which would shadow `::gentoo` by overlay priority and confuse anyone with both repositories.
- Alternative: no blocker, which allows two `claude` commands with different update settings.

### Release channels in the policy

**`PackagePolicy` gains an ordered `policyChannels :: [ReleaseChannel]`**, where `ReleaseChannel` has a label and an `UpdateSource`.

- An empty list means a single feed, so every existing entry is unchanged.
- For a channel package, `policySource` is the default channel's source, so `resolveSource` and code that wants "the" source keep working.
- `checkOne` sends a channel package to a new channel check. It fetches every channel through the existing `Fetcher` (each source is a plain `Http` source), builds the plan from `release-channels`, and returns `Outdated` lines with labels.
- A failed channel fetch fails the whole package, because a partial plan could prune a version that a channel still serves.

Alternatives:

- A new `UpdateSource` constructor holding several feeds would break `Fetcher`'s one-version contract and every source match.
- Plain keywords for `stable` would make the overlay's first stable-keyworded ebuild, claiming stability that is Anthropic's call.
- Slots in the bun-bin pattern would double the installed size and need per-slot drop-in and wrapper ownership. The `stable` slot would also be empty whenever the channels coincide.

### Serving by rank, and the planned set

**Rank local versions newest first. Channel `i` is served by rank `i`, clamped to the oldest.** With `latest` before `stable`, two ebuilds map naturally: the newer serves `latest`. One ebuild serves both channels.

An ahead channel keeps its serving version in the planned set, so a `latest` rollback upstream never deletes or downgrades what users have.

The rank rule needs no stored state. It is correct because `stable` is always a former `latest`, so its version is never newer than `latest`'s.

### Channel units: copy, then retire or keep

**One unit per channel line.** The unit writes `<pn>-TO.ebuild` with the newest local body, and deletes `FROM` in the same commit only when `FROM` is outside the planned set and no later unit starts from it.

- A daily `latest` bump is therefore one rename-like commit and one gate, as today.
- A version that becomes `stable` is kept, like bun-bin's add-keep.
- Copying the newest body, rather than renaming each channel's own file, means a `-r1` fix to the `latest` ebuild reaches the next `stable` version too.
- Revisions follow the GitMv rule: the new file has no `-rN`.

Leftovers (a version no channel needs and no unit retired, as when `stable` catches up with `latest`) go to the existing prune unit:

- `pruneExtras` currently takes a `RuntimeLanePlan` only to read its unique PVs. It will take the planned version list instead, so DepsAndAssets and channel callers share it. It moves with the prune unit itself (dirty check, held-entry registration, egencache paths, gate, commit) out of `Materialize.hs` into `src/Update/Apply/Prune.hs` (`runPruneUnit`), so the channel driver in `GitMv.hs` does not import the materialize module.
- The commit message stays `category/package: prune obsolete ebuilds`, and the gate is `GatePrune`.

Implementation sketch in `src/Update/Apply/GitMv.hs`:

- A channel driver loops the plan's lines.
- Each line reuses `requirePackageMd5Cache`, the dirty check (with the involved paths from `release-channels`), the atom-closure guard for the retired version, `finishGitMvManifest`, `gatePendingGitMv` and `commitPendingGitMv`.
- `SuccessLine.slLabel` carries `(latest)` or `(stable)`.
- After the last line succeeds, it calls the shared prune unit.

### Check cache

**A third payload, `ChannelsPayload` (label to remote PV).** It is stored only after every channel fetch succeeds. The fingerprint's source identifier lists each channel's label and source in order.

The schema version stays `1`: the cache is a local, rebuildable file, and an unreadable entry is already a miss.

### `Unsupported` is not fetched by `outdated`

**`checkOne` returns a new `UpdateStatus` constructor, `SkippedUnsupported Text`, before any fetch.** The progress row finishes with "unsupported", nothing is written to stdout, and no warning is logged.

This is what lets the key package use `Unsupported` with an honest source (its key URL). It also removes craft-fonts' recurring warning.

- Alternative: a deliberately unfetchable source, which would hide a policy fact behind a fake URL.
- Alternative: a new static policy kind, which would be a new concept for the same behavior.

### Downloads and signature checks

**`claude.zst` per platform, renamed `claude-code-${PV}-<platform>.zst`.** Both channel ebuilds share one Manifest, so every distfile carries the version, as kiro-cli-bin's do. `.zst` needs `unpacker.eclass`; Portage's own `unpack` lacks `.zst` in EAPI 8.

With `verify-sig`, `src_unpack`:

1. runs `verify-sig_verify_detached` on `claude-code-${PV}-manifest.zst.json`, using `VERIFY_SIG_OPENPGP_KEY_PATH=/usr/share/openpgp-keys/anthropic-claude-code.asc`;
2. requires `jq -r .version` to equal `${PV}`;
3. pipes `jq` output in the form `<checksum>  claude-code-${PV}-<platform>.zst` into `verify-sig_verify_unsigned_checksums - sha256` for the selected distfile;
4. unpacks the `.zst`.

The platform string comes from `ARCH` and `ELIBC`, the same mapping `SRC_URI` uses.

Alternatives:

- GitHub tarballs plus `SHASUMS256.txt`, which the eclass reads natively but which are about 140 MB more per version and lag about 3 h.
- `sed` over the JSON, which breaks if the formatting changes.
- Verifying in the manager with `gpgv` or a Haskell OpenPGP library, which duplicates what the gate already checks against the exact staged files.

### Update guard and settings

**Native installs use a drop-in, `50-claude-code-bin.json`.** It covers every way Claude starts and needs no wrapper. A different filename from `::gentoo`'s `managed-settings.json` keeps an operator's own file untouched. The ebuild writes its `env` object from USE flags in `src_install`.

**Prefix installs use a wrapper at `${EPREFIX}/usr/bin/claude`,** and the binary goes in `${EPREFIX}/usr/libexec/claude-code-bin/`.

- The prefix cannot place a drop-in where Claude looks.
- env.d covers login shells only, and the spikes show that one unguarded start installs an unmanaged copy that shadows the package.
- The wrapper also confines `SSL_CERT_FILE` (for `system-certs`) to Claude. Under env.d it would change TLS for every program in a login shell.

Alternatives:

- env.d, the kiro and deno precedent.
- A wrapper on native installs too, which would duplicate the drop-in.
- Having claude-agent-acp's wrapper set the variables, which covers only one launcher.

### USE flags

- **`+command-sandbox`:** bubblewrap and socat, which Claude's sandbox runs. This mirrors kiro-ide-bin's flag. The seccomp filter is bundled.
- **`alsa`:** alsa-lib, which voice input loads with `dlopen`.
- **`+system-ripgrep`:** `sys-apps/ripgrep[pcre]` plus `USE_BUILTIN_RIPGREP=0`. `[pcre]` matches the bundled ripgrep's features for a future `-P` use that smoke could not see, and costs nothing with ripgrep's default `+pcre`.
- **`system-certs`:** `CLAUDE_CODE_CERT_STORE=system` and ca-certificates. Off by default because upstream's default `bundled,system` already reads the system store, and an empty system store silently falls back to the bundled one.
- **`tmux`:** a runtime dependency only, off by default.
- **`verify-sig`:** off by default, by Gentoo convention. Smoke turns it on, so every published version was verified.

`REQUIRED_USE` lists the five x86-64-v2 flags on amd64, per the disassembly. No flag selects the libc, because `ELIBC` does.

### Key package

**`sec-keys/openpgp-keys-anthropic-claude-code-20260401` inherits `::gentoo`'s `sec-keys.eclass`.** It uses `SEC_KEYS_VALIDPGPKEYS=( '31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE:anthropic-claude-code:manual' )` and `SRC_URI` from Anthropic's URL, renamed `anthropic-claude-code-${PV}.asc`. The eclass fails the build on a different or extra primary key and installs `/usr/share/openpgp-keys/anthropic-claude-code.asc`.

**Its policy is `Unsupported`.** A key change is a security decision that needs a person to edit the pin, so the manager only has to detect changes. The detection is claude-code-bin's networked `key-current` smoke check:

- It runs `wget` (present in both images) on the key URL.
- It finds the installed key version with `portageq best_version` and the overlay with `portageq get_repo_path`.
- It compares size and SHA-512 with that version's Manifest `DIST` line.

The check runs at every claude-code-bin gate, about daily. It catches a revocation, a new subkey or an in-place edit before the key package's own Manifest breaks fresh installs.

Alternatives:

- A key-watch update source: a new source kind and Manifest hash parsing (today's parser reads only name and size), for an event not seen in nine months.
- A build-time key refresh, which smoke's network sandbox forbids. It would also depend on keyserver.ubuntu.com, where anyone can upload.
- The key in claude-code-bin's `files/`, against Gentoo's sec-keys convention.

### claude-agent-acp

**Revbump the newest ebuild.**

- `RDEPEND` gains `|| ( dev-util/claude-code-bin dev-util/claude-code )` in the existing USE conditional. Portage keeps whichever provider is installed, and picks claude-code-bin for a new install.
- The wrapper tests `[ -x @EPREFIX@/usr/bin/claude ]` at run time and falls back to `/opt/bin/claude`. `hprefixify` prefixes both paths.
- The DepsAndAssets template is the newest ebuild, so later versions inherit the change.

Smoke:

- `acp-session` reuses kiro-cli-bin's FIFO handshake shape, under `strace -f -e trace=execve`.
- `acp-fallback` runs the same workload inside `unshare --user --map-root-user --mount`. That workload mounts a tmpfs on `${EPREFIX}/opt`, bind-mounts `${EPREFIX}/usr/bin/claude` at `${EPREFIX}/opt/bin/claude`, and binds an empty non-executable file over `${EPREFIX}/usr/bin/claude`.
- The definition's `package.use` swaps the AVX/AVX2 flags for `dev-util/claude-code` for the x86-64-v2 flags for `dev-util/claude-code-bin`.

Alternative: provider variants in the smoke engine (two runs per ebuild), deferred as their own change.

### Smoke checks for claude-code-bin

The checks, with offline expectations confirmed by spikes:

- `version`
- `doctor`
- `update-guard`
- `loads`, which branches on `ccEprefix` like kiro's `modesAre`
- `search`
- `key-current`, the only networked check

The `search` expectation reads the path on the `Search:` line, not the status word, which varied between spikes (`OK` against `Not checked`).

The definition's `package.use` enables `verify-sig` and the five CPU flags. All other flags stay at their defaults.

## Risks / Trade-offs

- **[Risk] `outdated` text and README change for craft-fonts.** Its warning disappears. → Acceptable: the warning never led to an action, and the craft-fonts spec only requires that no bump is reported.
- **[Risk] Each claude-code-bin bump runs `ebuild manifest` over two channel ebuilds' distfiles,** with eight `.zst` files, about 1 GB the first time. Kept versions are already in the distfile cache. → Accepted. A bump fetches only the new version's four files.
- **[Risk] Copying the newest body to a `stable` version could carry a `latest`-only fix that does not fit the older binary.** → The gate tests every new version before it is committed, and the body has no version-specific logic.
- **[Risk] Doctor wording may change upstream.** → Checks assert the stable phrases found in 2.1.354, and a wording change fails the gate loudly rather than passing a broken guard. The spec names the phrases, so updating them is a spec change.
- **[Risk] An older release may not honor `DISABLE_INSTALLATION_CHECKS`.** → 2.1.345, the previous `stable` release, warns natively that `~/.local/bin` is not on `PATH` even with the variable set, so its `doctor` check fails. 2.1.351, 2.1.352 and 2.1.354 honor the drop-in. The `stable` seed is therefore `2.1.351`, the release before `stable`'s `2.1.352`, rather than the previous `stable` release.
- **[Risk] The `key-current` check depends on `downloads.claude.ai` at gate time.** → The same host serves every download the gate just installed, so it adds no new outage surface.
- **[Risk] The fallback check relies on unprivileged user namespaces in the container.** → Both images passed the spike, and kiro-ide-bin's bubblewrap check already relies on the same capability.
- **[Risk] The prefix `doctor` output was not captured line by line in a spike.** → Native output was. The prefix wrapper exports the same variables, and the first prefix smoke run is the proof. A difference is a spec correction before any update.
- **[Risk] The channels may have moved past `2.1.355` and `2.1.352` before seeding.** → The seed task re-reads both feeds. When a feed has moved, the task seeds one release behind the new value on each channel and updates the seed spec's PVs before committing.
- **[Risk] Operators who already ran Anthropic's installer keep a `~/.local/bin/claude` that shadows the package.** → The `pkg_postinst` elog names both paths.

## Migration Plan

1. Manager first:
   - channels, the Unsupported skip and the cache payload;
   - both policy entries and smoke definitions, plus the claude-agent-acp definition change;
   - README;
   - then `just check`.

   Smoke needs a definition for every policy package before it can test the seeds.
2. Overlay seeds as local signed commits, in dependency order:
   1. The key package, because claude-code-bin's `verify-sig` build dependency needs it.
   2. claude-code-bin at both channel seeds.
   3. The claude-agent-acp revbump, because its smoke installs claude-code-bin.
3. Procedure steps:
   - **Steps 3 and 4:** `smoke` of the three packages, which emerges and checks every seed ebuild in throwaway native and prefix containers.
   - **Steps 5 and 6:** `outdated` and the operator's `update` on a TTY. `update` gates, commits and pushes, including the seed commits.
   - **Steps 7 and 8:** the update gate, plus a `smoke` afterwards.
   - **Steps 9 and 10:** skipped (prebuilt).
4. After `update` publishes, the operator emerges `dev-util/claude-code-bin` on the host. Portage removes `::gentoo`'s `dev-util/claude-code` through the blocker, and `claude-agent-acp` keeps working through the `/usr/bin/claude` preference.

Rollback:

- Before `update` pushes: drop the local overlay commits and revert the manager commit.
- After it pushes: unmerge `dev-util/claude-code-bin` and re-emerge `dev-util/claude-code`. The adapter wrapper falls back to `/opt/bin/claude` automatically.
