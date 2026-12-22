# Proposal

## Why

The overlay depends on `::gentoo`'s `dev-util/claude-code` for Claude Code. That ebuild needs AVX and AVX2, installs to `/opt/bin`, follows one release channel, and is outside the manager's `outdated`, `update` and gated publishing. A manager-tracked `dev-util/claude-code-bin` follows Anthropic's daily `latest` channel and keeps a `stable` fallback in the tree. It also verifies Anthropic's release signatures in the gate and turns self-updates off in both smoke types.

## What Changes

- Seed `dev-util/claude-code-bin` at two ebuilds, one release behind each channel: `2.1.354` (`latest` was `2.1.355`) and `2.1.351` (`stable` was `2.1.352`) on 2026-12-22.
  - `KEYWORDS="-* ~amd64 ~arm64"`, `LICENSE="all-rights-reserved"`.
  - Downloads are the per-version CDN `claude.zst` files, for glibc and musl on both arches, renamed so each distfile carries `${PV}`.
  - The package blocks `dev-util/claude-code`.
- Install natively to `/usr/bin/claude` with a managed-settings drop-in, `/etc/claude-code/managed-settings.d/50-claude-code-bin.json`.
  - The drop-in turns off updates and installation checks.
  - It selects the system ripgrep (`+system-ripgrep`) and the system certificate store (`system-certs`, off by default).
- In a Gentoo Prefix, install the binary to `${EPREFIX}/usr/libexec/claude-code-bin/claude`, give it the prefix loader through `mndz-prefix-loader`, and make `${EPREFIX}/usr/bin/claude` a wrapper.
  - The wrapper exports the same settings, plus `SSL_CERT_FILE` under `system-certs`.
  - A wrapper is needed because Claude reads managed settings only from the host's `/etc/claude-code`.
- USE flags: `alsa`, `+command-sandbox` (bubblewrap, socat), `+system-ripgrep` (`sys-apps/ripgrep[pcre]`), `system-certs`, `tmux`, `verify-sig`.
  - amd64 requires the x86-64-v2 CPU flags: `popcnt`, `sse3`, `ssse3`, `sse4_1`, `sse4_2`.
- `verify-sig` checks the signed `manifest.zst.json` with Anthropic's key, then checks each download's SHA-256 from that manifest.
  - The key comes from a new package, `sec-keys/openpgp-keys-anthropic-claude-code-20260401`, which pins fingerprint `31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE` through `sec-keys.eclass`.
- **Release channels:** a `GitMvAndManifest` policy may name ordered release channels. `dev-util/claude-code-bin` follows `latest` (the default) and `stable` from the CDN version feeds.
  - `outdated` prints one labelled line per channel with a gap, for example `2.1.354 -> 2.1.355 (latest)`, and a `PV -> removed` line for a version no channel needs.
  - `update` writes each missing channel version from the newest ebuild, in its own gated, signed commit. It removes a version no channel needs, either in that commit or in a gated prune commit.
  - Other GitMv packages are unchanged: one unlabelled line and a rename.
- **Unsupported packages are not fetched by `outdated`.** The key package uses `Unsupported`, like `media-fonts/craft-fonts`. `outdated` writes no line for either and no longer logs craft-fonts' "no comparable tags" warning.
- Smoke:
  - **claude-code-bin** checks: version, the managed update guard, no install warnings, a refused `claude update`, the binary loads with the right loader, the system ripgrep is in use, and a networked `key-current` check. That check fails when Anthropic's published key no longer matches the key package's Manifest.
  - **The key package** checks the installed fingerprint.
  - **claude-agent-acp** checks: an offline ACP session whose strace shows `${EPREFIX}/usr/bin/claude` was run, and the same session in a user and mount namespace, where the wrapper must fall back to `${EPREFIX}/opt/bin/claude`.
- `dev-util/claude-agent-acp` gets a `-r1`:
  - it depends on `|| ( dev-util/claude-code-bin dev-util/claude-code )`;
  - its wrapper uses `${EPREFIX}/usr/bin/claude` when that is executable, otherwise `${EPREFIX}/opt/bin/claude`;
  - its smoke definition sets the x86-64-v2 flags for `dev-util/claude-code-bin`.
- README documents channel lines and the Unsupported skip in `outdated`.

## Non-goals

- Packaging from source or npm (`@anthropic-ai/claude-code`), GitHub release tarballs, `SHASUMS256.txt`, the `.deb`, or the raw uncompressed binaries.
- Slots for channels, or plain (`amd64`) keywords for the `stable` channel. Both channel ebuilds are `~arch`, and Portage picks `latest`.
- A key-watch update source or automatic key bumps. Key changes surface as a failing `key-current` check and a manual bump.
- A build-time key refresh (`VERIFY_SIG_OPENPGP_KEY_REFRESH`). Smoke builds are network-sandboxed.
- Provider variants in the smoke engine (one run per provider). The fallback is checked inside one run instead.
- Smoke runs with `system-certs`, `alsa` or `tmux` enabled, and the test-enabled emerges (steps 9–10). The package is prebuilt and exempt from `IUSE=test`.
- Changing `::gentoo`'s `dev-util/claude-code` or removing it from the host before `update` publishes the bumped overlay versions.
- Pushing the seed commits before the operator runs `update`, or switching the host's installed Claude Code before `update` has published.

## Capabilities

### New Capabilities

- `dev-util-claude-code-bin-seed`: Package identity, channel seeds, libc- and arch-selected CDN distfiles, signature verification, USE flags and dependencies, the native drop-in, and the prefix wrapper layout.
- `sec-keys-openpgp-keys-anthropic-claude-code-seed`: The Anthropic release-signing key package: identity, pinned fingerprint, source URL and install path.
- `release-channels`: Ordered release channels for `GitMvAndManifest` packages: which local version serves which channel, labelled `outdated` lines, and per-channel apply and prune units.

### Modified Capabilities

- `update-source`: `dev-util/claude-code-bin` maps to the `latest` and `stable` CDN version feeds. `sec-keys/openpgp-keys-anthropic-claude-code` has a source that is never fetched.
- `update-apply`: Policy entries for both packages. GitMv apply steps and dirty-path rules defer to `release-channels` for channel packages.
- `outdated-command`: Channel packages print labelled lines and removal lines. `Unsupported` packages are not fetched and print nothing.
- `check-cache`: A channel package's successful check stores one remote version per channel.
- `smoke-checks`: Definitions for `dev-util/claude-code-bin` and the key package, and the claude-agent-acp session and fallback checks.
- `overlay-test-use`: `dev-util/claude-code-bin` is exempt as a prebuilt package.
- `dev-util-claude-agent-acp-seed`: The `-r1` dependency and the wrapper's executable choice.

## Impact

- **Manager:**
  - Policy type and table (`src/Update/Types.hs`, `src/Update/Hardcoded.hs`).
  - Channel planning in `outdated` (`src/Update/Check.hs`) and in GitMv apply (`src/Update/Apply/GitMv.hs`, reusing the add-keep and prune-unit paths).
  - A third check-cache payload (`src/Update/CheckCache.hs`).
  - Smoke definitions (`src/Smoke/Definitions.hs`), tests under `test/`, and README.
  - `just check` is the gate.
- **Overlay:**
  - New `dev-util/claude-code-bin` (two ebuilds, `metadata.xml`, Manifest) and `sec-keys/openpgp-keys-anthropic-claude-code` (ebuild, `metadata.xml`, Manifest).
  - `dev-util/claude-agent-acp` `-r1` and its wrapper.
  - md5-cache for each.
  - These are the overlay's first uses of `verify-sig` and `sec-keys`.
- **Each `ebuild manifest`** of claude-code-bin downloads four `claude.zst` files per version (about 512 MB at `2.1.355`) plus two small signature files.
- **Gates:** a claude-code-bin gate fetches about 3 KB from `downloads.claude.ai` for `key-current`. claude-agent-acp's gate adds strace and two short sessions.
- **Operator:** emerges for procedure steps 3 and 7 run in throwaway containers. The host moves from `::gentoo`'s `dev-util/claude-code` to the overlay package after `update` publishes.
