# Design

## Context

See proposal.md for the motivation and the specs for the requirements. These facts shape the approach. They were measured on 2026-12-28 with Grok Bot 1.15.1 and Claude Desktop 20.3155.2, in containers with the smoke container's privileges.

| Fact | Evidence |
|---|---|
| The setuid helper cannot start from a path with a space. | With `--disable-namespace-sandbox`, the app at `/opt/Grok Bot` exits 133 with `LaunchProcess: failed to execvp`. The same files at `/opt/grok-bot` open a window with `chrome-sandbox` running. Upstream: electron#44414, open. |
| `sec-policy/apparmor-profiles` cannot be installed in a prefix. | Portage stops at `/etc/apparmor.d` with "files installed outside the prefix". None of its ebuilds uses `EPREFIX`. |
| Only testing versions of it are new enough. | `3.1.4` is stable; `4.1.1` and later are `~amd64`. |
| GTK without Wayland support breaks dialogs in a session without X. | A message box ends the app (exit 133), and an open dialog reports "cancelled" at once. With a Wayland-capable GTK, both stay open. |
| The setuid helper cannot work in a prefix. | It belongs to the prefix's owner. The app exits with "SUID sandbox helper binary was found, but is not configured correctly". |
| The app's own updater stays off at the new path. | From a path that no package manager claims, it reports itself as unmanaged and does not update. |

`update` exits with status `1` while the overlay branch is ahead of its upstream (`overlay-push`), which fixes the order of the release steps.

## Goals / Non-Goals

**Goals:**

- Every flag of both packages works where it can be enabled, and smoke shows it.
- One script starts an app on a virtual display for all three checks that need it.
- Later desktop apps get the same layout and checks without new decisions.

**Non-Goals:**

- A check in the manager that enforces the layout rule. The `files`, `loads` and `window` checks already fail on a wrong path.
- Per-type `package.use` lines in smoke definitions. `suid` and `apparmor` are harmless in a prefix once the dependency is fixed.

## Decisions

### D1: Rename the directory in `src_install`

`cp -a "opt/Grok Bot" "${ED}/opt/grok-bot"`, with every later path following. `QA_PREBUILT` becomes `opt/grok-bot/*`, and the wrapper in `files/` changes its last line. The AppArmor profile's path is still rewritten with `sed` and checked with `grep`, now natively too, because upstream's profile names the old path.

*Alternative: keep the directory and add a symlink without a space.* The app resolves its own path, so it would still start the helper through the real directory. Rejected.

### D2: AppArmor dependencies under `!prefix?`

```
apparmor? (
    !prefix? (
        >=sec-policy/apparmor-profiles-4.1.1
        sys-apps/apparmor
    )
)
```

Both ebuilds use the same block. Portage resolves it natively with all three AppArmor packages, and in a prefix without `apparmor-profiles`.

*Alternative: `REQUIRED_USE="apparmor? ( !prefix )"`.* It would take the profile from prefix users on hosts such as Ubuntu, who need it most. Rejected.

### D3: GTK carries the Wayland requirement

`x11-libs/gtk+:3[X,wayland?]` replaces `wayland? ( dev-libs/wayland )`, as in `claude-desktop-bin`. The flags lose their `+`, so the profile decides.

### D4: One virtual display script

`claudeDesktopWindowWorkload` already starts Xvfb and a D-Bus session, waits with a time limit, stops early when the app exits, and prints `<step> ok` lines for `validatesOk`. Its shared parts move to a helper that takes the app's command and its steps. Three workloads use it:

| Check | Command | Steps |
|---|---|---|
| Claude Desktop `window` | unchanged | unchanged |
| Grok Bot `window` | `grok-bot` | `window`, `link` |
| `setuid-sandbox`, both apps | the app's command with `--disable-namespace-sandbox` | `window`, `helper` |

- **Grok Bot's window** is found by its title, `Grok Bot`, with `xwininfo -root -tree`, because the app logs no line for it. This adds `x11-apps/xwininfo` and `x11-base/xorg-server` as extra atoms.
- **Its link** is `grokbot://` with no target. The running app logs `origin=second-instance` and rejects the link, so nothing is opened. The check looks for that text only.
- **The helper** is found in `ps -eo args`, on a line that begins with the installed `chrome-sandbox` path. Anchoring at the start keeps the check from finding itself. This step makes the check fail if a later Chromium drops the option and uses namespaces again.
- Neither app is ever started with `--no-sandbox`.

### D5: `apparmor-profile` checks the path, then the syntax

The script reads the quoted path from the profile's `profile` line and requires it to be the app's executable under `${EPREFIX}`, and to exist. A native run then runs `apparmor_parser -Q -K`, as `witen-warden-bin` does: `-Q` skips the kernel and `-K` the cache, so it needs no privilege. There is no parser in a prefix.

Both definitions accept `sec-policy/apparmor-profiles` from testing, because runs otherwise accept testing keywords only for the overlay's packages.

### D6: Push the revisions before `update`

1. Smoke `grok-bot-bin-1.15.1-r1` and `claude-desktop-bin-20.3155.2-r1`, natively and in the prefix, while they are uncommitted. `smoke` tests the worktree as it is.
2. Commit both locally, signed. The operator tries both on their own machine.
3. Push both together after the operator approves.
4. Run `update` for `grok-bot-bin`, which carries the new body to the newest version.

`claude-desktop-bin` has no newer release, so its revision needs this push in any case.

*Alternatives: write the newest Grok Bot version by hand,* which leaves the bump untested on the new body; *or let `update` push local commits,* which removes a deliberate check. Both rejected.

### D7: The layout rule is its own spec

`prebuilt-package-layout` holds the rule, and the package specs hold the exact paths. It names `dev-util/kiro-ide-bin` as the one exception. The change that moves that package removes the exception.

## Risks / Trade-offs

- **Users who start `/opt/Grok Bot/grok-bot` directly, or allow it in a local AppArmor or firewall rule, lose that path.** → The commit message names both paths. `/usr/bin/grok-bot` does not change.
- **`grok-bot-bin` loses sound, notifications or Wayland dialogs on a profile that sets none of the three flags.** → Desktop profiles set them. The commit message names the flags.
- **If Grok Bot ever forces an update, its screen links an AppImage instead of an rpm.** → Neither fits Gentoo; `update` delivers the new version.
- **The window title or the log text changes in a new release.** → The check fails and names the step, and the version is held, not published.
- **`setuid-sandbox` for Claude Desktop needs its login page.** → It fails when Anthropic's site is down, as `window` does; the gate can be run again.
- **Claude Desktop in a prefix with `suid` and `apparmor` on** had not been run when this was designed. → The first full run on 2026-12-28 passed every check, without `--no-sandbox` and without the AppArmor packages.

## Migration Plan

Portage installs `/opt/grok-bot`, then removes the files it owns in `/opt/Grok Bot`. The app's settings are in the user's home directory, outside the package; the operator's upgrade confirms that the sign-in survives. To roll back, revert the overlay commit; Portage then offers the earlier version as a downgrade.
