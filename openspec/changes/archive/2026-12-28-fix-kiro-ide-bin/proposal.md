# Proposal

## Why

`dev-util/kiro-ide-bin` claims `kiro://` links with a menu entry that cannot carry one, so a browser sign-in never returns to the app. KDE's launcher shows an error, and GNOME's opens a second, empty window. Because the entry exists, Kiro does not install its own link handler either.

No smoke check covers this. The link checks of the other two desktop apps would not have found it, because they hand the link to the command and not to the menu entry.

The package also differs from those two apps in ways that hurt users: it installs under `/usr/share`, it accepts a GTK that lets a message box end the app in a Wayland session, and it asks people to change a file mode by hand.

## What Changes

- **`kiro://` links reach the running app.** They get their own menu entry, `kiro-url-handler.desktop`, the name that Kiro itself looks for. The package now also refreshes the desktop's list of link handlers when it is installed or removed.
- **The app moves from `/usr/share/kiro` to `/opt/kiro`,** as the layout rule asks. The rule loses its only exception. `/usr/bin/kiro` keeps its name.
- **A link stays at `/usr/share/kiro/kiro`.** A Kiro that found no link handler wrote one in the home directory with that path. On KDE, such a handler would otherwise start nothing after the move.
- **USE flags follow the profile:**
  - `wayland` requires a GTK built with Wayland support.
  - `pulseaudio` and `libnotify` replace two unconditional dependencies. Kiro starts without either.
- **`suid`**, off by default, installs the sandbox helper setuid root. It replaces the message that asked for a manual `chmod`.
- **`apparmor`**, off by default, installs a profile that lets the app create user namespaces.
- **Corrected dependencies:** `x11-misc/xdg-utils` is added, because Kiro runs its programs. `app-shells/bash-completion` is dropped, because it is only needed to read a completion file that is installed anyway.
- **`microsoft-auth` can be enabled again.** It asked for slot `3` of `net-libs/libsoup`, which Gentoo calls `3.0`, so Portage refused the install.
- **The menu shows Kiro's icon.** It was installed in a size that the icon theme does not list, so desktops showed a blank page instead.
- **The menu entry drops `--ozone-platform-hint=auto`,** an option that this version of Kiro does not have.
- **New smoke checks for `kiro-ide-bin`:** `window`, `setuid-sandbox` and `apparmor-profile`, natively and in a prefix, all offline.
- **All three desktop apps' `window` checks open their link through the installed menu entry,** as a browser does.
- **Release:** `kiro-ide-bin-1.7.76-r1`, smoke-tested, tried by the operator, and then pushed.

## Non-goals

- **New releases of `grok-bot-bin` and `claude-desktop-bin`.** Only their smoke checks change.
- **Offering Kiro for text files or directories.** The menu entry still accepts files, but no file type names it.
- **Signing in to Kiro.** Neither smoke nor the operator has an account. Tests cover the link that a sign-in returns through, up to the running app.
- **Editing files in home directories.** The package leaves existing link handlers alone and keeps them working.
- **A working `suid` flag in a prefix.** The helper must belong to root, and a prefix has no root.
- **Moving single prebuilt programs** such as `dev-lang/bun-bin` to `/opt`. That is a separate change.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `dev-util-kiro-ide-bin-seed`: Install path, link handler, USE flags, dependencies, sandbox helper mode, AppArmor profile, the link at the old path, and the installation messages.
- `prebuilt-package-layout`: `dev-util/kiro-ide-bin` is no longer exempt.
- `smoke-checks`: `kiro-ide-bin` gains the three desktop app checks, and all three apps open their link through the menu entry.
- `update-apply`: The Kiro bump scenario names the new install path.

## Impact

- **Manager:** the smoke definitions of the three apps (`src/Smoke/Definitions.hs`), with tests in `test/Test/SmokeDefinitions.hs` and `test/Test/Apply.hs`. No command, option or config key changes, so README, CONTRIBUTING and AGENTS stay as they are. `just check` is the gate.
- **Overlay:** one revision of `dev-util/kiro-ide-bin`, with `files/kiro-prefix`, a new `files/kiro.apparmor`, `metadata.xml` and the md5-cache. The downloads do not change, and there is no assets release.
- **Users of `kiro-ide-bin`:** anything that names a path under `/usr/share/kiro`, other than the program itself, must change. A profile that does not set `wayland`, `pulseaudio` or `libnotify` turns them off on upgrade.
- **Smoke time:** `kiro-ide-bin` runs gain a virtual X server and two more starts of the app, each a few seconds long.
