# Tasks

The overlay is `../mndz-overlay`. Groups 1 and 2 change only the manager, group 3 only the overlay.

## 1. Links through the menu entry

- [x] 1.1 Change `linkStep` and the session's `opened` function in `src/Smoke/Definitions.hs` to run `gio open` with a link, and use the links and messages of design D5 for Grok Bot and Claude Desktop. In `testGrokBotWindowReal` and `testClaudeDesktopWindowReal`, add a stand-in `gio` that starts the app's command the way its entry says. Verify that `just coverage 'window names the step'` covers, for both apps:
  - a pass, natively and in a prefix, with the link opened by `gio` and never given to the command by the script;
  - an entry that drops the link: the app reports only a second start, and the check fails naming the link step;
  - an app that loses the first link while its page loads: the link is opened again and the check passes;
  - an app that exits after the link: the check fails and does not open the link again;
  - a launcher that finds no handler and exits non-zero: the check fails and shows the launcher's message.

## 2. Kiro IDE smoke

- [x] 2.1 Add `kiroIdeApp` and the `window` check to `kiroIdeDef` as in design D6, with `x11-base/xorg-server` as a second extra atom, the virtual display's USE line, and `xdgUtilsUse`. Update `testKiroIdeChecks` and `testUseAndGroups`. Test the real script with stand-ins. Verify that `just coverage 'kiro-ide'` covers:
  - a pass, natively and in a prefix, offline, with both options of D6 and no `--no-sandbox`;
  - an app that exits first (without waiting for the full limit), a window that never becomes ready, and a dropped link, each naming its step;
  - an app that prints its environment to the log and never gets the link: the check fails.
- [x] 2.2 Add `setuidSandbox` and `apparmorProfile` for Kiro, `dev-util/kiro-ide-bin apparmor suid`, and the `sec-policy/apparmor-profiles` keyword. Add Kiro to `desktopApps` in the tests, so that both shared tests cover three apps. Verify with `just coverage 'SmokeDefinitions'`, and that the test that lists every networked check still lists five.
- [x] 2.3 Change `/usr/share/kiro` to `/opt/kiro` in the Kiro ebuild and its assertion in `test/Test/Apply.hs`. Verify that `just coverage 'Kiro IDE GitMv'` passes, and that `grep -rn 'usr/share/kiro' src test` finds nothing.
- [x] 2.4 Run `just check`. Verify that it passes with no new coverage exception, disabled warning, or stan or weeder change.

## 3. Ebuild revision

Work in the overlay worktree with nothing staged, because `gencache` commits whatever is staged.

- [x] 3.1 Rename `kiro-ide-bin-1.7.76.ebuild` to `-r1` with plain `mv`, and apply design D1 to D4: the `xdg` eclass, `/opt/kiro` and `QA_PREBUILT`, the symlink at the old path, both menu entries, `IUSE`, the dependencies, the helper's mode, the profile and the messages. Correct the `net-libs/libsoup` slot to `3.0`. Change the last line of `files/kiro-prefix` and add `files/kiro.apparmor`. If Kiro has released a newer version by then, still revise this one. Verify with `bash -n`, and that `/usr/share/kiro` remains only in the symlink. Verify with a pretended install that Portage can resolve the package with `USE=microsoft-auth`.
- [x] 3.2 Update `metadata.xml`: the new path, and a `<use>` section that describes `apparmor`, `command-sandbox`, `microsoft-auth` and `suid`, with the first two and `suid` in the wording of `claude-desktop-bin`. Verify with `xmllint --noout --nonet`, and that `pkgcheck scan` reports nothing new for the package, except that no musl profile can satisfy its dependencies (`NonsolvableDepsInDev`).
- [x] 3.3 Run `just run smoke --type all kiro-ide-bin grok-bot-bin claude-desktop-bin` with the uncommitted ebuild. Verify that:
  - all three pass every check, natively and in the prefix;
  - the prefix install of `kiro-ide-bin` lists neither `sec-policy/apparmor-profiles` nor `sys-apps/apparmor`;
  - `desktop-file-validate` accepts both installed Kiro entries.
- [x] 3.4 Ask the operator to run `just run gencache kiro-ide-bin` on their TTY. Verify that only this package and its cache entry changed, and that its Manifest `DIST` lines are unchanged.
- [x] 3.5 After the operator confirms, make one signed local commit, `dev-util/kiro-ide-bin: 1.7.76-r1`, with what `gencache` committed folded in. The message names the old and new path, the link fix with its new entry, the three flags that now follow the profile, and the slot fix for `microsoft-auth`. Do not push. Verify that `git log -1 --format='%G? %s'` prints `G`.

## 4. Operator's test and push

- [x] 4.1 Ask the operator to upgrade on their machine and report on:
  - Portage reports no file collision, and `/usr/share/kiro` holds only the symlink;
  - the application menu shows Kiro with its icon.

  The operator has no Kiro account, so test the installed package in a private KDE session with a virtual Wayland display and an empty home, and verify that:
  - `kde-open` delivers `kiro://smoke/` and `kiro://kiro.oauth/callback` to the running app, without a second window;
  - the same links arrive through a home directory's handler that names `/usr/share/kiro/kiro`;
  - the app keeps running while it shows a message box.

  A failure that the package causes stops the push. Fix it, repeat 3.3 for this package, and amend the local commit.
- [x] 4.2 After the operator approves the push, push the commit. Verify that `git -C ../mndz-overlay status -sb` shows the branch level with its upstream.
- [x] 4.3 Run `just run outdated kiro-ide-bin`. If it names a newer version, ask the operator to run `just run update kiro-ide-bin` on their TTY, and verify that there is one signed, pushed commit whose ebuild body equals the `-r1` body. If not, record that here. Result on 2026-12-28: `1.7.76` is the newest version, so no `update` run was needed.

## 5. Final check

- [x] 5.1 Change the Purpose of `openspec/specs/dev-util-kiro-ide-bin-seed/spec.md` to name `/opt/kiro`, because a delta cannot change it. Verify that the Purpose no longer names `/usr/share/kiro`.
- [x] 5.2 Run `just check` and `openspec validate fix-kiro-ide-bin --strict` on the finished tree. Verify that both pass, and that `grep -n 'share/kiro' README.md CONTRIBUTING.md AGENTS.md` finds nothing.

## Workflow follow-up

- Sync the deltas into the living specs and archive this change (`/mndz-openspec-finish`).
- The next change is the single prebuilt programs under `/opt` with links in `/usr/bin`. It adds their line to the layout rule.
- The general scheme for ebuilds per release channel and architecture is still owed as well.
