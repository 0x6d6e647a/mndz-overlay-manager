# Proposal

## Why

Anthropic publishes Claude Desktop for Linux only as a Debian package in its own apt repository. Gentoo has no ebuild for it, so there is nothing for the manager's `outdated`, `update` and gated publishing to track. A `dev-util/claude-desktop-bin` package gives the overlay the prebuilt app, natively and in a Gentoo Prefix, with its update path covered by the smoke gate.

## What Changes

- **Seed `dev-util/claude-desktop-bin`** at `20.3155.1`, one release behind `20.3155.2` on 2026-12-28.
  - `KEYWORDS="-* ~amd64 ~arm64"`, `LICENSE="all-rights-reserved"`, downloads from Anthropic's apt pool.
  - The app goes to `/opt/claude-desktop`, with `/usr/bin/claude-desktop` as its command.
  - No apt source, signing key or Debian maintainer script is installed or run.
- **USE flags:** `+command-sandbox apparmor cowork gnome libnotify pulseaudio suid wayland`. `libnotify`, `pulseaudio` and `wayland` follow the profile.
  - `cowork` installs qemu and virtiofsd and links qemu's firmware at the paths the app opens, on both architectures.
  - `apparmor` needs `>=sec-policy/apparmor-profiles-4.1.1`, because the profile uses the `abi/4.0` rules.
- **Update notice off (native).** A managed-settings file sets `disableAutoUpdates`. Without it, the app announces versions from Anthropic's repository before the overlay has them.
- **Gentoo Prefix.** The binaries get the prefix loader, and the command becomes a wrapper that sets the prefix's font configuration.
  - With `cowork`, three paths built into the app are replaced by variables that the wrapper sets. Cowork then uses the prefix's own qemu, firmware and virtiofsd.
- **New update source: apt package indexes.** The version is the newest one that every architecture's index lists.
  - An architecture that is published late delays the bump instead of failing the check.
- **Smoke checks**, native and in a prefix:
  - version, loader and fonts;
  - a networked `window` check: the app shows its login page on a virtual display, reads the managed settings (native), and accepts the `claude://` link that browser sign-in uses to return to it;
  - Cowork's parts: the firmware boots in qemu, virtiofsd listens, and the app finds all three;
  - a networked `signed-index` check that both architectures' `.deb` files are the ones Anthropic signed.
- README documents the apt index source in `outdated`.

## Non-goals

- **A general scheme for keeping one ebuild per release channel and architecture.** It becomes its own change. Claude Desktop for Linux has one channel, and its two architectures are published together.
- **Fixing `dev-util/grok-bot-bin`'s USE flags and AppArmor dependency.** Also its own change.
- **Starting a Cowork VM in smoke.** It would need `/dev/kvm`, `/dev/vhost-vsock`, a relaxed system call filter and a 1.4 GB image in the smoke container. The operator checks one Cowork chat by hand instead.
- **Signing in during smoke.** No account or credential enters a container.
- **Turning the update notice off in a prefix.** The app reads managed settings only from the host's `/etc/claude-desktop`, where a host administrator may keep their own.
- **Test-enabled emerges.** The package is prebuilt and exempt from `IUSE=test`.
- **Building from source, repackaging the macOS or Windows builds, or plain (`amd64`, `arm64`) keywords.**

## Capabilities

### New Capabilities

- `dev-util-claude-desktop-bin-seed`: Package identity, apt pool downloads, USE flags and dependencies, native and prefix install layouts, Cowork's parts, the AppArmor profile, and the managed-settings file.

### Modified Capabilities

- `update-source`: An apt package index source, its newest-common-version rule, and the `dev-util/claude-desktop-bin` mapping.
- `update-apply`: The `dev-util/claude-desktop-bin` policy entry, and a bump that leaves the ebuild body unchanged.
- `check-cache`: The entry fingerprint covers an apt source's package name and every index URL.
- `smoke-checks`: The `dev-util/claude-desktop-bin` definition, and its place in the shared Electron font check.
- `overlay-test-use`: `dev-util/claude-desktop-bin` is exempt as a prebuilt package.

## Impact

- **Manager:**
  - An `UpdateSource` constructor (`src/Update/Types.hs`), its fetch and index parser (`src/Update/Http.hs`), dispatch (`src/Update/Check.hs`) and cache identifier (`src/Update/CheckCache.hs`).
  - The policy entry (`src/Update/Hardcoded.hs`) and smoke definition (`src/Smoke/Definitions.hs`).
  - Tests under `test/` and README. `just check` is the gate.
- **Overlay:** new `dev-util/claude-desktop-bin` (ebuild, `metadata.xml`, Manifest, `files/`) and its md5-cache. It reuses `mndz-prefix-loader.eclass` and `sec-keys/openpgp-keys-anthropic-claude-code`. No assets release.
- **Network:** `outdated` reads two indexes of about 95 KB each. Each `ebuild manifest` downloads two `.deb` files of about 180 MB each. Each smoke run downloads the arm64 `.deb` for `signed-index`.
- **Smoke time:** the first run for a new qemu version builds qemu, about 10 minutes for each smoke type. Later runs reuse the cached package.
- **Operator:** signs in to the seed on their own machine before the update steps. Between the seed commit and that test, `update` must not run for other packages, because it would push the seed.
