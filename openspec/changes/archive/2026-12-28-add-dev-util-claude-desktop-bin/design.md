# Design

## Context

See proposal.md for the motivation. What shapes the approach:

- **Upstream publishes only an apt repository** for Linux: one `stable` suite, amd64 and arm64, about 87 versions kept in each index. There is no plain-text or JSON version feed. The four existing source kinds (`GitHub`, `Npm`, `Http`, `HttpJson`) cannot read an index.
- **The index is not sorted by version.** Upstream publishes backports, so its last entry can be older than its highest.
- **The app is Electron.** `dev-util/grok-bot-bin` and `dev-util/kiro-ide-bin` already solve the prefix loader (`mndz-prefix-loader.eclass`), the font wrapper and the font smoke check. `kiro-ide-bin` also patches a path built into its app for prefix installs.
- **Cowork runs a VM.** The app opens qemu, a firmware image and virtiofsd at fixed host paths, one string each in `resources/app.asar`.
- **Smoke containers** have `SYS_ADMIN`, Docker's default system call filter and no devices. Checks run offline as an unprivileged user unless they declare network.

A draft ebuild was built and run in throwaway containers on 2026-12-27 and 2026-12-28, natively and in the prefix image. Risks lists what the draft did not cover.

## Goals / Non-Goals

**Goals:**

- One new source kind that any apt repository could use, not a Claude-specific fetcher.
- An ebuild whose body never changes on a bump.
- Cowork from the overlay's own dependencies in both install types.
- A gate that fails when upstream changes something that the ebuild relies on.

**Non-Goals:**

- Verifying apt signatures inside `outdated` or `update`. The smoke gate does it, as it does for claude-code-bin.
- Changes to the smoke harness: no new container privilege, device or per-type USE field. The existing definition fields are enough.
- Release channels for this package, and per-architecture versions.

## Decisions

### 1. A new `UpdateSource` constructor for apt indexes

Add `AptIndex { aptPackage :: Text, aptIndexUrls :: [Text] }` to `UpdateSource`, with `fetchAptIndexWithHttp` next to the other feed readers in `src/Update/Http.hs`. It reuses `getUrlBody`, so retries, error texts and the failing-host warning come for free.

The parser splits the body at blank lines and reads the `Package` and `Version` fields at the start of a line. Continuation lines start with a space, so they cannot be mistaken for a field. A version that is not a numeric PV is skipped, as an unparseable GitHub tag is.

`updateSourceId` gives `apt:<package>:<url>,<url>`. The payload stays the latest-remote one, so `CheckCache` needs no new schema.

*Alternatives:* fetching `Release` or `InRelease` (no package versions in them); a JSON or plain-text feed (none exists for Linux); the compressed index (the plain one is about 95 KB).

### 2. The newest common version

Take the versions that every index lists, then the highest. `grok-bot-bin` and `kiro-ide-bin` must fail when their feeds disagree, because each feed shows only the current version. An index keeps old versions, so a common one exists while one architecture lags.

Over the last 40 releases, the two architectures were uploaded at most 11 seconds apart. The rule therefore rarely matters, but it costs nothing and never blocks an update.

*Alternatives:* failing on disagreement (blocks updates for no reason); following amd64 (the arm64 download might not exist, and `ebuild manifest` fails).

### 3. Install layout

Upstream's tree goes to `/opt/claude-desktop`, matching the other Electron apps. The bundled `virtiofsd` is removed: the app uses it only on Ubuntu 22, and `cowork` installs Gentoo's.

Natively the command is a relative symlink. In a prefix it is a wrapper that puts the prefix's fonts directory first in `FONTCONFIG_PATH`. The desktop entry's `Exec` lines get the prefix's full path, because the host's browser starts the app to return the sign-in link and does not have the prefix on its `PATH`.

### 4. Dependencies, and USE flags that follow the profile

The unconditional dependencies come from the libraries the binary links, plus the ones it cannot work without:

- `>=sys-libs/glibc-2.34`, `sys-apps/dbus`, `virtual/libudev`, `dev-libs/{expat,glib:2,nspr,nss}`
- `app-accessibility/at-spi2-core:2`, `app-crypt/libsecret`, `net-print/cups`
- `media-libs/{alsa-lib,libglvnd,mesa}`, `media-video/pipewire`
- `x11-libs/{cairo,gtk+:3,libX11,libxcb,libXcomposite,libXdamage,libXext,libXfixes,libxkbcommon,libXrandr,pango}`
- `sys-apps/xdg-desktop-portal`, `x11-misc/xdg-utils`

`libnotify`, `pulseaudio` and `wayland` have no `+`: desktop profiles already set them. A default-on `wayland` would make every prefix run rebuild gtk+ and mesa.

- **`wayland`** only matters through `x11-libs/gtk+:3[wayland]`. With gtk+ built without it, the app aborts on a pure Wayland session.
- **`libnotify`** is optional. The app sends its own notifications straight to `org.freedesktop.Notifications`. Without the library, only two other paths are lost: Electron's built-in one, which upstream can switch the app to remotely, and notifications raised by a web page.
- **`suid`** is for hosts with unprivileged user namespaces off, where the app refuses to start without it.
- **`apparmor`** is for kernels that restrict user namespaces through AppArmor. There the app crashes at startup without a profile. The profile uses `abi/4.0`, which `sec-policy/apparmor-profiles` ships from 4.1.1. The dependency makes Portage refuse older ones instead of installing a profile that cannot load.

### 5. Cowork firmware comes from qemu

The app opens its firmware with `format=raw`. qemu's own `edk2-x86_64-code.fd` and `edk2-aarch64-code.fd` are raw. The 4 MB and arm64 images of `sys-firmware/edk2-bin` are qcow2 and qemu refuses them when opened as raw. The ebuild links qemu's files at the paths the app opens, so no firmware package is needed.

### 6. Cowork in a prefix: same-length replacement

In a prefix with `cowork`, `src_prepare` replaces each built-in path string with `process.env.<NAME>`, padded with spaces to the old length. The prefix wrapper exports the variables:

| Built-in string | Variable |
|---|---|
| `"/usr/bin/qemu-system-x86_64"`, `"/usr/bin/qemu-system-aarch64"` | `COWORK_QEMU` |
| `"/usr/share/OVMF/OVMF_CODE_4M.fd"`, `"/usr/share/AAVMF/AAVMF_CODE.fd"` | `COWORK_FIRMWARE` |
| `"/usr/libexec/virtiofsd"` | `COWORK_VFSD` |

The app derives the firmware's variable-store path from the code path, so both links must sit in the same directory. The archive's index stores offsets, and equal lengths leave them valid. Plain `sed` is enough, with no archive tool or Python dependency.

The guard requires each string exactly once before the edit and an unchanged file size after it. Otherwise the build dies and names the string.

*Alternatives:*
- **Forbidding `cowork` in a prefix:** simple, but Cowork then depends on what the host has installed.
- **Writing the prefix path into the string:** longer than the original, so the archive must be rebuilt with new offsets.
- **Mount namespaces in the wrapper:** would hide host paths from the whole app.

### 7. The update notice

`/etc/claude-desktop/managed-settings.json` holds `{"disableAutoUpdates": true}`. The app has no environment variable for it and reads one file, not a directory of drop-ins. Installed under `/etc`, it is protected when an administrator edits it.

The setting has a side effect: the app's own copy of Claude Code no longer updates itself, and changes only with app releases.

A prefix install leaves the notice on. The path could be redirected as in decision 6, but the app would then ignore settings that a host administrator put in `/etc/claude-desktop`.

### 8. Smoke definition

`package.use` is `dev-util/claude-desktop-bin cowork`, the existing GTK, PulseAudio and xdg-utils lines, `x11-libs/libxkbcommon X`, and a small `x11-base/xorg-server` (`xvfb minimal -xorg -udev -elogind -systemd`). The other flags stay at their defaults. The extra atoms are `dev-debug/strace`, `x11-base/xorg-server`, `app-crypt/gnupg` and `sec-keys/openpgp-keys-anthropic-claude-code`.

| Check | What it runs |
|---|---|
| `version` | `claude-desktop --version`; the first line is the bare PV |
| `loads` | the loader trace of `/opt/claude-desktop/claude-desktop` |
| `fonts` | `claude-desktop --v=0` without a display. `--v=0` is what makes the app print the missing-display message |
| `window` | networked. The app on `Xvfb`, then `claude-desktop claude://…` as a second process; reads the app's `main.log` |
| `cowork` | qemu boots the firmware with software emulation, virtiofsd opens its socket, and a traced start shows the app finding all three |
| `signed-index` | networked, see decision 9 |

`window` needs network because the app shows its window only after the login page has loaded. Offline, the log never reports it as shown. Natively, the same log also names the managed setting that the app read. `window` and `cowork` need no account. The `cowork` trace uses one file per thread (`strace -ff`), as the Kiro policy check does, because a shared file splits calls over two lines.

The gate does not start a Cowork VM. That needs `/dev/kvm`, `/dev/vhost-vsock` and a relaxed system call filter, which the container must not have.

### 9. `signed-index` verifies both architectures

The chain is: Anthropic's key, `Release.gpg`, `Release`, each architecture's `Packages`, the `.deb`'s SHA-256, and the Manifest's SHA-512 of the same file. A `.deb` that Portage verified against the Manifest is then the one Anthropic signed. Smoke installs only amd64, so the check downloads the arm64 `.deb` itself.

It uses the detached `Release.gpg`. gpg reports a bad signature for the published `InRelease`, whose content is the same. It requires `VALIDSIG` with fingerprint `31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE`, not just gpg's exit status.

*Alternative:* checking in the manager at fetch time. It would put gpg handling into `outdated`, while the gate already blocks publishing.

### 10. The operator's sign-in test comes before the first bump

The seed is a signed local commit that is not pushed. The operator's Portage reads the overlay's working tree, so they can emerge the seed at once.

- **These failures stop the change:** signing in, staying signed in after a restart, and the update notice appearing. The seed is one release behind, so a working notice would show.
- **A failing Cowork chat** stops it only when our packaging is the cause. Otherwise the result is recorded.

## Risks / Trade-offs

- **[Upstream changes a Cowork path string]** It did so in the 1.x and 2.x releases, but not in any release sampled since 5.11492.0. → The prefix build dies naming the string, so the gate holds the bump. The fix is a new ebuild revision. Native installs are unaffected.
- **[Upstream starts enforcing archive integrity on Linux]** The edited archive would then not start. Today it is not enforced. → The prefix `window` check fails and holds the bump.
- **[The app's log messages change]** `window` reads four of them. → The check names the missing one. The fix is in the smoke definition.
- **[qemu builds slowly]** About 10 minutes per new qemu version and smoke type. → The binary package is cached; only the first run pays.
- **[Anthropic's hosts are down during a gate]** `signed-index` or `window` fails and holds the bump. → `update` can be run again later, as with claude-code-bin's `key-current`.
- **[Not in the draft ebuild]** The managed-settings file (tested by hand only), the prefix paths in the desktop entry, and the post-install message. → Tasks 5.2 to 5.4 add and check them.
- **[Prefix window test used `--no-sandbox`]** The native one did not. → The `window` check never passes that option, so the first prefix run shows whether the sandbox starts there.
- **[Not tested]** arm64 hardware, a signed-in session, and a signed-in Cowork chat in a prefix. → arm64 stays `~arm64`. The operator's test covers the signed-in native session.

## Migration Plan

1. Land the manager change with a green `just check`.
2. Seed the overlay package in a signed local commit, run smoke, then the operator's sign-in test.
3. `outdated`, then `update`, which publishes the seed and the bump together. No other package may be updated between the seed commit and this step.

Rollback before the push is dropping the local seed commit. After it, revert the overlay commits and remove the policy entry and smoke definition together, since a test requires them to match.
