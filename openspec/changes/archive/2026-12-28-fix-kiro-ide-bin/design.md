# Design

## Context

See proposal.md for the motivation and the specs for the requirements. These facts shape the approach. They were measured on 2026-12-28 with Kiro IDE 1.7.76, Grok Bot 1.16.0 and Claude Desktop 20.3155.2. A draft of the new ebuild was installed natively and in a prefix, in containers with the smoke container's privileges.

| Fact | Evidence |
|---|---|
| The published menu entry loses links. | GNOME's launcher (`gio open`) starts a second, empty window. KDE's shows an error and starts nothing. With `--open-url %U`, both deliver the link. |
| Kiro leaves link handling to an entry that it finds. | At startup it asks for the handler of `kiro://` and skips its own registration when there is one. |
| Nothing in Kiro depends on `/usr/share/kiro`. | From `/opt/kiro`, the window, link, policy, font and version checks pass natively and in a prefix. |
| Kiro's own handlers name the program by its full path. | It writes `Exec="<path of the program>" --open-url %U` to `~/.local/share/applications/kiro-url-handler.desktop`. |
| Such a handler breaks on KDE when that path is gone. | `gio` falls back to the package's entry; KDE starts nothing. With a symlink at the old path, the link arrives. |
| Kiro starts without libnotify and libpulse, and not without ALSA. | It opens the first two by name when they exist, and links ALSA. |
| GTK without Wayland support breaks dialogs in a session without X. | A message box ends Kiro (exit 133), and an open dialog reports "cancelled" at once. With a Wayland-capable GTK, both stay open. |
| `--ozone-platform-hint` does nothing. | Kiro's command warns that it does not know the option, and the program does not contain it. |
| One Kiro window uses 39 of the 64 MB of `/dev/shm` that a smoke container has. | A second window filled it and ended the app. With `--disable-dev-shm-usage`, the peak is 1 MB. |
| Claude Desktop logs `second-instance` for every second start. | The message also appears when the menu entry drops the link. |
| Claude Desktop can lose a link that arrives while its page loads. | It waits up to 10 seconds for the page and then logs `Timed out waiting for mainView`. In 29 runs, it lost the first link 10 times, and never the second. Once the page has loaded, links arrive at once. |

## Goals / Non-Goals

**Goals:**

- Smoke covers the whole path of a sign-in link: the list of handlers, the menu entry, the command and the running app.
- Kiro uses the display helper that the other two apps use, without a special case in it.
- Nobody has to do anything by hand after the upgrade.

**Non-Goals:**

- Testing links with KDE's launcher in smoke. It would add most of KDE's libraries to three packages' runs. Both launchers read the same entry.
- Checking Wayland dialogs in smoke. The dependency on a Wayland-capable GTK covers them.

## Decisions

### D1: A separate entry for links

`kiro.desktop` keeps `%F` and loses its mime type. `kiro-url-handler.desktop` gets the scheme, `--open-url %U` and `NoDisplay=true`. Both are written in `src_install`, like the current entry, because upstream's tarball has none.

The icon goes to `/usr/share/pixmaps`, where Gentoo's `vscode` has its own. The image is 1024 pixels wide, and `hicolor-icon-theme` 0.17 does not list a directory of that size, so neither KDE nor GTK found the icon in `hicolor/1024x1024`.

The ebuild inherits `xdg`, which refreshes the desktop database after an install or removal. It then calls `xdg_pkg_postinst` before its own messages.

*Alternative: one entry with `--open-url %U`.* Files opened with Kiro would arrive as links. Rejected.

### D2: The app at `/opt/kiro`, and one symlink at the old path

`src_install` copies the tree to `/opt/kiro`, and `dosym -r /opt/kiro/kiro /usr/share/kiro/kiro` keeps old handlers working. The link is always installed, also in a prefix, where a handler names the same path under `EPREFIX`. Portage replaces the old file with the link without a collision.

*Alternatives: a message on upgrade,* which leaves the work to the user; *or deleting the old handlers from `pkg_postinst`,* which has root change personal files and misses homes that are not mounted. Both rejected.

### D3: Dependencies and flags as in the other two apps

- `x11-libs/gtk+:3[X,wayland?]`, `libnotify? ( x11-libs/libnotify )` and `pulseaudio? ( media-libs/libpulse )`.
- `fperms "$(usex suid 4755 0755)"` on `chrome-sandbox`.
- The AppArmor packages under `apparmor? ( !prefix? ( … ) )`.

`command-sandbox` does not change. `microsoft-auth` depends on `net-libs/libsoup:3.0` instead of `:3`, a slot that Gentoo does not have. `app-crypt/libsecret` stays unconditional.

### D4: Our own AppArmor profile

Upstream ships none. `files/kiro.apparmor` names the app, allows `userns`, does not confine it, and includes `local/kiro` when it exists. `@EPREFIX@` is replaced during the install. This is the shape of `claude-desktop-bin`'s profile, so the shared check reads it without changes.

### D5: The link step uses `gio open`

`linkStep` takes a link and the message that proves its arrival. The step opens the link up to three times and waits 15 seconds for the message after each, because Claude Desktop loses links that arrive too early. A link that the entry drops is never reported, however often it is opened. The step stops when the app exits, so that the entry does not start a new one. The session's `opened` function runs `gio open` with the link, and reports the launcher's own message when it fails. `gio` belongs to `dev-libs/glib`, which all three packages depend on, so no extra atom is needed. In a prefix, it finds the prefix's entries by itself.

| App | Link | Message in the running app's log |
|---|---|---|
| Grok Bot | `grokbot://` | `origin=second-instance` (unchanged; part of its report on the link) |
| Claude Desktop | `claude://cowork/smoke` | `claudeURLHandler: unrecognized cowork path` |
| Kiro IDE | `kiro://smoke/` | `handleProtocolUrl(): kiro://smoke/` |

None of the links has a target, so the apps report them and open nothing.

*Alternative: `xdg-open`.* Without a desktop session it parses entries with its own shell code and falls back to a list of browsers, which would blur a failure. Rejected.

### D6: Kiro's display definition

| Field | Value | Why |
|---|---|---|
| Name | `kiro` | Command, directory and profile name |
| Options | `--verbose --disable-dev-shm-usage` | Kiro logs to its output and stays attached; it cannot fill `/dev/shm` |
| Log | `$d/app` | Its own output |
| Window | `window reported ready` | Logged when the editor inside the window has loaded, which says more than a window title |

The three checks `window`, `setuid-sandbox` and `apparmor-profile` come from the shared functions and run offline. The definition gains `x11-base/xorg-server` as an extra atom, the virtual display's USE line, `apparmor suid` for the package, the `xmlto` flag that `xdg-utils` needs in a prefix, and the testing keyword for `sec-policy/apparmor-profiles`.

Stopping the `kiro` command does not stop the app, because the command is a script. The app ends within two seconds after the helper closes the virtual display, so the helper stays as it is.

### D7: Push the revision directly

Upstream has no version newer than 1.7.76, and `update` refuses to run while the overlay has unpushed commits.

1. Smoke `kiro-ide-bin-1.7.76-r1` while it is uncommitted, together with the two published apps, whose checks changed.
2. Commit it locally, signed. The operator upgrades. The installed package is then tested in a private KDE session, without an account.
3. Push after the operator approves.
4. If a newer version exists by then, run `update` after the push.

## Risks / Trade-offs

- **A user chose `kiro.desktop` as the default for `kiro://` links by hand.** That choice still names the entry without the scheme, so links stay broken for them. → They never worked with that entry. The commit message names the new entry.
- **Something else names a path under `/usr/share/kiro`,** such as a local AppArmor or firewall rule. → The commit message names both paths. `/usr/bin/kiro` does not change.
- **Sound, notifications or Wayland dialogs disappear on a profile that sets none of the three flags.** → Desktop profiles set them. The commit message names the flags.
- **A new release changes one of the log messages.** → The check fails and names the step, and the version is held, not published.
- **Kiro's verbose log prints its environment.** Text that the script exports would match the search and pass the check falsely. → The expected text stays in the script file. A test covers an app that prints its environment.
- **`gio` and KDE could treat an entry differently.** → Before the push, `kde-open` opens links for the installed app in a private KDE session.
- **Nobody has completed a sign-in,** because no account is available. → The tests cover the link `kiro://kiro.oauth/callback`, on which a sign-in returns, up to the running app. What Kiro does with a valid reply is upstream's code, which the package does not change.

## Migration Plan

Portage installs `/opt/kiro`, then removes the files it owns in `/usr/share/kiro` and leaves the symlink. Settings, extensions and the sign-in are in the user's home directory. To roll back, revert the overlay commit; Portage then offers the earlier version as a downgrade.
