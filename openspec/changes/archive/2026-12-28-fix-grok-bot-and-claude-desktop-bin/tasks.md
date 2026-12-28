# Tasks

The overlay is `../mndz-overlay`. Groups 1 and 2 change only the manager, group 3 only the overlay.

## 1. Grok Bot smoke: new path and window check

- [x] 1.1 Move the shared parts of `claudeDesktopWindowWorkload` in `src/Smoke/Definitions.hs` to one virtual display helper (design D4): the display, the D-Bus session, the time limits, the early stop and the `<step> ok` lines. Verify that `just coverage 'claude-desktop-bin'` passes with `testClaudeDesktopWindowReal` unchanged.
- [x] 1.2 Change `/opt/Grok Bot` to `/opt/grok-bot` in `grokBotDef`, and in the tests in `test/Test/SmokeDefinitions.hs` and `test/Test/Apply.hs`. Verify that `just coverage 'grok-bot'` and `just coverage 'Grok Bot GitMv'` pass, and that `grep -rn 'opt/Grok Bot' src test` finds nothing.
- [x] 1.3 Add the offline `window` check to `grokBotDef`, with the extra atoms `x11-base/xorg-server` and `x11-apps/xwininfo` and the X server's USE line from `claudeDesktopDef`. Test the real script with stand-in programs. Verify that `just coverage 'grok-bot'` covers:
  - a pass, natively and in a prefix;
  - no window, an app that exits first (without waiting for the full limit), a link command that fails, and a link that does not reach the running app, each naming its step;
  - no `--no-sandbox` in any command.

## 2. Setuid and AppArmor checks for both apps

- [x] 2.1 Add `setuid-sandbox` to `grokBotDef` (offline) and `claudeDesktopDef` (networked), as in design D4. In a prefix it only reads the helper's mode. Extend the test that lists every networked check to five. Verify with stand-ins that it:
  - passes with a window and a running helper;
  - fails with the app's own message when the app exits;
  - fails naming the helper when a window appears without one;
  - in a prefix, passes for mode `4755`, fails for `0755`, and starts no app.
- [x] 2.2 Add the offline `apparmor-profile` check to both definitions, as in design D5. Verify with stand-ins that a valid profile passes natively and in a prefix, that a parser error fails only this check, that a profile naming another path or a missing executable fails and names the path, and that a prefix run does not call `apparmor_parser`.
- [x] 2.3 Enable `apparmor suid` for both packages, keeping `cowork` for Claude Desktop, and accept `sec-policy/apparmor-profiles` in both definitions. Verify with `testUseAndGroups` and `just coverage 'SmokeDefinitions'`.
- [x] 2.4 Run `just check`. Verify that it passes with no new coverage exception, disabled warning, or stan or weeder change.

## 3. Ebuild revisions

Work in the overlay worktree with nothing staged, because `gencache` commits whatever is staged.

- [x] 3.1 Rename `grok-bot-bin-1.15.1.ebuild` to `-r1` with plain `mv`, and apply design D1 to D3: install path, `QA_PREBUILT`, `IUSE`, dependencies, AppArmor block and profile rewrite. Change the last line of `files/grok-bot-prefix`. In a prefix, rewrite the desktop file's `Exec` lines and stop the build when one does not start the prefix's command, as `claude-desktop-bin` does. Verify with `bash -n`, and that `Grok Bot` with a space remains only where the ebuild reads upstream's files and in the description.
- [x] 3.2 Update the package's `metadata.xml`: the new path, and descriptions for `apparmor` and `suid` in the wording of `claude-desktop-bin`. Verify with `xmllint --noout --nonet`, and that `pkgcheck scan` reports nothing new for either package, except that no musl profile can satisfy `>=sys-libs/glibc-2.34` (`NonsolvableDepsInDev`), which `claude-desktop-bin` reports already.
- [x] 3.3 Rename `claude-desktop-bin-20.3155.2.ebuild` to `-r1` with plain `mv`, and put its AppArmor dependencies under `!prefix?` (design D2). If Anthropic has released a newer version by then, still revise this one. Verify that the diff to the published ebuild is only that block and the comment line that explains it.
- [x] 3.4 Run `just run smoke --type all grok-bot-bin claude-desktop-bin` on the uncommitted ebuilds. This is the first full run of Claude Desktop in a prefix with `suid` and `apparmor`. Verify that:
  - both pass every check, natively and in the prefix;
  - the prefix install lists neither `sec-policy/apparmor-profiles` nor `sys-apps/apparmor`;
  - the installed profile and desktop entry in the prefix name paths under `/home/prefix/gentoo`.

  If a prefix run fails because of `suid` or `apparmor`, stop and update the design before going on.
- [x] 3.5 Ask the operator to run `just run gencache grok-bot-bin claude-desktop-bin` on their TTY. Verify that only these two packages and their cache entries changed, and that every Manifest `DIST` line is unchanged.
- [x] 3.6 After the operator confirms, make one signed local commit for each package, with what `gencache` committed folded in: `dev-util/grok-bot-bin: 1.15.1-r1` and `dev-util/claude-desktop-bin: 20.3155.2-r1`. The first message names the old and new path and the three flags that now follow the profile. Do not push. Verify that `git log -2 --format='%G? %s'` prints `G` for both.

## 4. Operator's test and push

- [x] 4.1 Ask the operator to emerge both revisions on their machine and report on:
  - Grok Bot starts, is still signed in, and shows its About or another message box in their session without closing;
  - `/opt/Grok Bot` is gone, or what is left in it;
  - Claude Desktop starts and is still signed in.

  A failure that a package causes stops the push. Fix it, repeat 3.4 for that package, and amend its local commit.
- [x] 4.2 After the operator approves the push, push both commits together. Verify that `git -C ../mndz-overlay status -sb` shows the branch level with its upstream.

## 5. Move Grok Bot to the newest version

- [x] 5.1 Run `just run outdated grok-bot-bin`. Verify that it names the newest upstream version and exits `0`. If there is none newer than 1.15.1, record that here and skip 5.2 and 5.3. (2026-12-28: `1.15.1-r1 -> 1.16.0`, exit `0`.)
- [x] 5.2 Ask the operator to run `just run update grok-bot-bin` on their TTY. Do not start it unattended. Verify that:
  - there is one signed, pushed commit, `dev-util/grok-bot-bin: <newest>`, gated natively and in the prefix;
  - only `GROK_BOT_COMMIT` differs from the `-r1` body, and the `-r1` ebuild is gone;
  - the smoke logs show `window`, `setuid-sandbox` and `apparmor-profile` passing for the new version.
- [x] 5.3 Ask the operator to upgrade. Verify that `grok-bot` starts and is still signed in.

## 6. Final check

- [x] 6.1 Run `just check` and `openspec validate fix-grok-bot-and-claude-desktop-bin --strict` on the finished tree. Verify that both pass, and that `grep -nE 'Grok Bot/|grok-bot' README.md CONTRIBUTING.md AGENTS.md` still finds nothing that names the old path.

## Workflow follow-up

- Sync the deltas into the living specs and archive this change (`/mndz-openspec-finish`).
- Two changes are owed next, in this order: `dev-util/kiro-ide-bin` (its move to `/opt`, which removes its exception from `prebuilt-package-layout`, and its GTK dependency), then the single prebuilt programs under `/opt` with links in `/usr/bin`.
- The general scheme for ebuilds per release channel and architecture is still owed as well.
