# Tasks

The overlay is `../mndz-overlay`. Groups 1 and 2 change only the manager, group 3 only the overlay.

## 1. Layout check

- [x] 1.1 Check the starting point. Verify that `openspec list` no longer shows `fix-kiro-ide-bin`, that the published `kiro-ide-bin` ebuild installs in `/opt/kiro`, and that both worktrees are clean.
- [x] 1.2 Add the `layout` check of design D3 to every definition named `-bin` where `smokeDefinitions` is built, and drop `filesExist` from `grokBotDef`. Update the tests that list these packages' checks. Test the real script on a stand-in tree with its own `CONTENTS`, natively and in a prefix. Verify that `just coverage 'layout'` covers:
  - passes for a single program, a second name for it, a program with a folder under `/usr/lib` or `/usr/libexec`, an app in `/opt`, a prefix script for each of the two kinds, and a package without an ELF file;
  - a failure for each of the seven rules in D3, naming the path at fault, and at most five paths for one rule;
  - that every definition named `-bin` has the check, Warden included, and no other definition has it;
  - that a misplaced program fails only `layout`.
- [x] 1.3 Say in the `smoke` section of `README.md` that every package named `-bin` is also checked for its install layout. Add a section to `CONTRIBUTING.md` on adding a prebuilt package, as in design D6. Verify that both texts agree with the `prebuilt-package-layout` delta, and that following the test by hand gives "split" for the installed `kiro-cli` and "self-contained" for the installed `grok-bot`.
- [x] 1.4 Run `just check`. Verify that it passes with no new coverage exception, disabled warning, or stan or weeder change.

## 2. Smoke

- [x] 2.1 Run `just run smoke --type all` for the nine packages named `-bin`. Verify that every version passes `layout`, natively and in the prefix, and that Warden, which has no prefix run, passes it natively. If a package fails `layout`, fix the check when it reads the package wrongly. When the package breaks the rule, stop and ask.

## 3. Description of kiro-cli-bin

- [x] 3.1 Correct the description in `dev-util/kiro-cli-bin/metadata.xml`: the package installs `kiro-cli` in `/usr/bin`, and on glibc its runtime in `/usr/lib/kiro-cli`. Verify with `xmllint --noout --nonet`, and that `pkgcheck scan` reports nothing new for the package.
- [x] 3.2 After the operator confirms, make one signed local commit with only that file, `dev-util/kiro-cli-bin: correct the description`. Verify that `git log -1 --format='%G? %s'` prints `G`.
- [x] 3.3 After the operator approves the push, push the commit. Verify that `git -C ../mndz-overlay status -sb` shows the branch level with its upstream. `update` refuses to run until then.

## 4. Final check

- [x] 4.1 Run `just check` and `openspec validate check-prebuilt-package-layout --strict` on the finished tree. Verify that both pass.

## Workflow follow-up

- Sync the deltas into the living specs and archive this change (`/mndz-openspec-finish`).
- Next: `update` removes `bun-bin` versions that no package pins. The unused 1.3.14 and 1.4.2 are its first case.
- Still owed after that: the general scheme for ebuilds per release channel and architecture.
