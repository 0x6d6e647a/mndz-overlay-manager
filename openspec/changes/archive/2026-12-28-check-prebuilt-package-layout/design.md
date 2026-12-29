# Design

## Context

See proposal.md for the reasons. Facts behind the rule:

- Gentoo's developer manual keeps `/opt` for applications that do not fit the standard layout, "particularly" prebuilt software that expects a single directory. Its QA policy forbids subfolders in `/usr/bin` and allows `/usr/libexec`. Arch's guideline is the same in shape: `/usr/lib/<package>` for a package's own modules, `/opt/<package>` for large self-contained packages.
- Each desktop app was started with its program in `usr/bin` and its other files in `usr/lib/<name>`. Claude Desktop, Grok Bot and Kiro IDE all failed on their own `libffmpeg.so`. With their files kept together, all three started. Java and Rust failed the same way, and Gentoo has both in `/opt`.
- `kiro-cli` looks for its runtime in `lib/kiro-cli` beside its `bin` folder. It starts from `/usr/bin` with the runtime in `/usr/lib/kiro-cli`.
- Portage's record of installed files (`/var/db/pkg/<category>/<name>-<version>/CONTENTS`) is readable by every user, natively and in the prefix image. In a prefix, its paths include `EPREFIX`.

## Goals / Non-Goals

**Goals:**

- A rule with one answer per package, which a person can test in a minute.
- One piece of checking code, with no list of packages or exceptions.

**Non-Goals:**

- Following every choice of Gentoo's own packages. They differ among themselves: its `claude-code` is a single program in `/opt/bin`.

## Decisions

### D1. The rule asks where files must be, not how many there are

A count cannot decide it. Gentoo's `telegram-desktop-bin` has two program files and needs `/opt`, because its helper folder must sit beside the program. Warden has six and must stay in `/usr/bin`, the path its AppArmor profile attaches to. No threshold puts both in the right place.

"Unmodified" means without a patch, an option or a variable that tells the program where its files are. Setting the prefix's loader does not count, because it does not depend on the layout.

### D2. `/usr/libexec` stays allowed

Arch avoids it. Gentoo allows it, Warden's units name `/usr/libexec/witen-warden`, and `claude-code-bin` keeps the program behind its prefix script there. A package uses one folder of its own, in one of the two places. `/usr/lib64` is not among them, so that there is nothing to choose.

### D3. One `layout` check, added where the definitions meet

`smokeDefinitions` adds a `layout` check, as the last one, to every definition whose package name ends in `-bin`. No definition mentions it.

The check is one shell script that reads the tested version's `CONTENTS`, including the revision in its path. A program file is a regular file that starts with the four bytes of an ELF file. A file that the check's user can run but not read counts as one, so that it is not passed over. The check fails when:

1. the record is missing or empty;
2. a program file is anywhere but directly in `/usr/bin`, in a folder under `/usr/lib` or `/usr/libexec`, or in a folder under `/opt`;
3. program files are in more than one such folder, or both in an `/opt` folder and in `/usr`;
4. the `/opt` folder holds only one file, has a character in its name that the layout rule forbids, or has no command of its name in `/usr/bin`;
5. a link in `/usr/bin` does not lead, by real path, to a file that can be executed;
6. a script in `/usr/bin` does not name the folder that holds the package's program files, if there is one;
7. the package has no command in `/usr/bin`.

All paths are under `${EPREFIX}`. The check prints the paths at fault, at most five per rule, so that a package with many misplaced files keeps a readable log.

A prototype passed for the eight packages that are installed here in their current layout, Warden included, and for mock-ups of the two prefix shapes with a script. It failed for Kiro IDE's old location and for mock-ups of rules 1 to 5.

*Alternatives:* a helper that each definition calls is easy to forget for a new package. A list of expected paths per package repeats the ebuild. A check in the ebuilds would run on users' machines.

### D4. What the check does not cover

It cannot tell that software in `/opt` would also run split up. The opposite mistake needs no rule: software that is split although it must not be fails to start, and its `version` or `loads` check fails.

### D5. Only one existing check goes

`grokBotDef` drops `filesExist`, because `layout`, `loads` and `fonts` cover both files. `loads` becomes its first check. The parts of `claude-code-bin`'s `loads` check that look at the location stay: they say which of two allowed layouts belongs to which kind of install.

### D6. Where the rule is written

The `prebuilt-package-layout` spec holds the rule and names the layout of each current package. `CONTRIBUTING.md` gets a short section on adding a prebuilt package: the rule, the test by hand, and the instruction to add the package to that spec. The README only says that the check exists.

## Risks / Trade-offs

- [A new package cannot follow the rule] → Its run fails at `layout`. Changing the rule or the check is then a visible decision.
- [A script-only package named `-bin`, such as a Java tool, has no program file] → Rules 2, 3 and 6 have nothing to look at, and rules 4, 5 and 7 still apply.
- [An app that installs an extra program file in `/usr` by design] → Rule 3 fails it. None of the nine packages does.
- [The rule can disagree with Gentoo] → Accepted. Zig runs split up, but Gentoo's `zig-bin` is in `/opt`.
