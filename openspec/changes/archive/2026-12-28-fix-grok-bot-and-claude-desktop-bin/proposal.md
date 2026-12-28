# Proposal

## Why

Two of the overlay's prebuilt desktop apps have flags that do not work. `USE=suid` stops `dev-util/grok-bot-bin` at startup, because the app cannot run its sandbox helper from a path with a space (`/opt/Grok Bot`). `USE=apparmor` cannot be installed in a Gentoo Prefix with `dev-util/claude-desktop-bin`, because it pulls in a package that installs files outside the prefix. No smoke check covers either flag, so `update` would publish the next such fault too.

## What Changes

- **`dev-util/grok-bot-bin` moves to `/opt/grok-bot`.** `/usr/bin/grok-bot`, the desktop entry and the link schemes keep their names. Portage removes `/opt/Grok Bot` on upgrade.
- **Its USE flags follow the profile.** `wayland`, `pulseaudio` and `libnotify` are no longer on by default.
  - `wayland` now requires a GTK built with Wayland support. Without it, a message box ends the app in a Wayland session. The old flag only added a library that the app never opens.
- **Its other dependencies are corrected:** `>=sys-libs/glibc-2.34` is added, and five packages that the app does not use directly are dropped.
- **In a prefix, its desktop entry starts the prefix's command** by its full path, so the host's browser can hand it a link.
- **`apparmor` pulls in the AppArmor packages on native installs only,** for both apps. In a prefix, the host loads profiles. The prefix still gets the profile file, attached to its own copy of the app.
- **New smoke checks:**
  - `grok-bot-bin`: a window opens on a virtual display, and a `grokbot://` link reaches the running app. Native and prefix, offline.
  - Both apps: a native start that can only use the setuid sandbox helper.
  - Both apps: the AppArmor profile names the installed app, and natively `apparmor_parser` accepts it.
- **A written rule for prebuilt desktop apps:** the app's directory goes to `/opt/<name>`, without spaces, with its command in `/usr/bin`.
- **Releases:** `grok-bot-bin-1.15.1-r1` and `claude-desktop-bin-20.3155.2-r1` are smoke-tested and pushed together. `update` then moves `grok-bot-bin` to the newest version.

## Non-goals

- **`dev-util/kiro-ide-bin`.** Its move from `/usr/share/kiro` and its GTK dependency are the next change. The layout rule names it as an exception until then.
- **Single prebuilt programs** such as `dev-lang/bun-bin` and `dev-util/claude-code-bin`. Moving their files under `/opt` is a third change, which also adds their line to the layout rule.
- **A working `suid` flag in a prefix.** The helper must belong to root, and a prefix has no root.
- **Loading a profile, or testing on a kernel that restricts user namespaces, in smoke.** Both need privileges that the smoke container does not have.
- **Letting `update` start with unpushed overlay commits.** Its refusal is deliberate.
- **Signing in to either app during smoke.**

## Capabilities

### New Capabilities

- `prebuilt-package-layout`: Where the overlay's prebuilt packages install their files, starting with desktop apps that ship as one directory.

### Modified Capabilities

- `dev-util-grok-bot-bin-seed`: Install path, USE flags, dependencies, AppArmor dependencies by install type, and the prefix's desktop entry.
- `dev-util-claude-desktop-bin-seed`: The AppArmor dependencies apply to native installs only.
- `smoke-checks`: The new path in `grok-bot-bin`'s `loads` check, its `window` check, and the setuid and AppArmor checks of both apps.
- `update-apply`: The Grok Bot bump scenario names the new install path.

## Impact

- **Manager:** the two smoke definitions and their scripts (`src/Smoke/Definitions.hs`), with tests in `test/Test/SmokeDefinitions.hs` and `test/Test/Apply.hs`. No command, option or config key changes, so README, CONTRIBUTING and AGENTS stay as they are. `just check` is the gate.
- **Overlay:** a revision of each package, `grok-bot-bin`'s `files/grok-bot-prefix` and `metadata.xml`, and the md5-cache. The downloads do not change, and there is no assets release.
- **Users of `grok-bot-bin`:** anything that names `/opt/Grok Bot` must change. A profile that does not set `wayland`, `pulseaudio` or `libnotify` turns them off on upgrade.
- **Smoke time:** `grok-bot-bin` runs gain a virtual X server. The first prefix run may build it from source; later runs reuse the package. `claude-desktop-bin` gains one more start of the app, which needs network.
