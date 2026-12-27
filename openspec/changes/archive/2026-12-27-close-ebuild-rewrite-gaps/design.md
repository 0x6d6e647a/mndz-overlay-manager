# Design

## Context

See proposal.md for the motivation. All facts are from 560eef4 in the manager and bf35b07 in the overlay. A prototype of the manager part ran in a scratch copy. Its numbers are named as such below.

Facts that shape the approach:

- The gate passes at 560eef4 with `HK_CACHE=0 hk check --all`.
- Gentoo has SBCL 2.6.9 stable and 2.6.11 testing. Autolith 0.71.1 needs 2.6.6, and every release from 0.72.0 needs 2.6.10. So `0.71.1` stays in the overlay for the stable lanes.
- `update autolith` copies the newest local ebuild, and refuses a template with uncommitted changes. It always takes the newest upstream release, which was 0.81.0 when this was written, not 0.80.0. Upstream released 0.81.1 and 0.81.2 during the work. What this design says about 0.81.0 also holds for 0.81.2, see task 1.7.
- `Update.EbuildText` walks an ebuild as the shell reads it. It knows where comments, functions and arrays are, but reports only assignments.
- The old rewrites and the prototype gave the same files for all 62 overlay ebuilds with new versions, except for two comments in `cmake-language-server`. With the current versions, all 21 rewrites that apply (9 Go, 5 Node.js, 2 SBCL, 2 Python, 2 Bun, 1 Dolt) gave the ebuilds on disk.

### Summary for later sessions

The "After" columns are filled in during implementation.

| Topic | Before | After |
|-------|--------|-------|
| Coverage | 84142 of 96847 expressions (86.88%), 6558 of 8487 alternatives (77.27%) | 84319 of 96885 expressions (87.02%), 6563 of 8449 alternatives (77.67%). Another run of the same code covered 84324 expressions |
| Floors | 86.5, 77.0, 60.0 per module | Unchanged, the gate asks for no raise |
| Autolith in the overlay | `0.71.1-r3`, `0.79.1` | `0.71.1-r4`, `0.81.2` (overlay 272a817, f501bd5, 49357f2) |
| `just check` on a clean tree | 0.02 s, runs only the preflight | Runs the build, coverage, stan and weeder steps, or reuses their recorded passes |

What happened to each item:

| # | Item | Before | Handled | After |
|---|------|--------|---------|-------|
| 1 | Four autolith messages with a fixed SBCL version, in both ebuilds | Published; two are installed | D1, D2 | No fixed version in `0.71.1-r4`, `0.79.1-r1` and `0.81.2` |
| 2 | The install check demands `:sbcl-minimum-version-blob`, which 0.81.0 no longer records | `update autolith` would stop in `src_install` | D3 | `update autolith` published 0.81.2 |
| 3 | `replaceDoltAtom` changes blockers, `dev-db/doltgres`, comments and messages, and accepts an atom that is only in a comment | Silent, not triggered | D5 | Only `dev-db/dolt` atoms change; a blocker or a missing atom is an error |
| 4 | An upper bound on a runtime becomes a lower bound | Silent, not triggered | D6 | Refused with line and atom |
| 5 | A new Python slot changes comments and messages | Silent, not triggered | D7 | Comments and messages stay; an unusual array is refused |
| 6 | A Gentoo ebuild that is not UTF-8 or has no read permission stops the run (fault 14 of `test-weak-modules`) | Exception, not triggered | D9 | Skipped with one warning; an unlistable directory fails only its packages |
| 7 | `parseBunEnginesMinimum` and `parseBareBunVersion` accept `1.2.3.4` (fault 17 of `property-test-parsers`) | Silent, not triggered | D10 | Refused, in `packageManager` too |
| 8 | A comment with `src_compile() {` hides the real function, and a `#` in `${v#v}` ends the line | Silent, not triggered | D4, D8 | Both read from the real function |
| 9 | `just check` skips four steps on a clean tree | Passes without checking | D11 | The four steps run or are reused |

What the search for other old rules found:

| Place | Fault | Handled | After |
|-------|-------|---------|-------|
| `ensureUvArchiveTag` in `Update.EbuildEdit` | Changes the first tag URL in the text, even in a comment, and leaves `SRC_URI` on the old tag | D7 | Changes only `SRC_URI` |
| `ebuildNeedsUvBody` in `Update.Adequacy` | Accepts a slot or a tag that is only in a comment | D7 | Reads the array and `SRC_URI` |
| `pythonSlot` in `Smoke.Floors` | Finds no slot when `PYTHON_COMPAT` spans lines | D7 | Reads the array |
| `parameterizeAssetsSrcUriFor`, `useAssetsRev`, `rewriteRustyV8AssetsTagFor`, `hasCratesAssetsSrcUriFor` and the checks for `crates.io` | Work on the whole text. A comment with an asset URL is changed, or hides a missing URL in `SRC_URI` | Recorded gap | Not changed |
| `GIT_CRATES` and the cargo hook lines | Old rules | Non-goal | Not changed |
| `Update.Apply.GitMv`, `Update.AtomClosure`, `Update.TagGuard`, `Update.Cargo.Crates`, `Smoke.Plan`, `scripts/`, `data/` | None. They use the two modules, or do not change ebuild text | Nothing to do | Only `Smoke.Plan` changed, for the slot of `pythonSlot` |

## Goals / Non-Goals

**Goals:**

- One walk over an ebuild decides what is a comment, a function, an array and an assignment. No rewrite in this change has its own rule for any of them.
- A rewrite that cannot do its job says so, with file and line where there is one.
- The current overlay ebuilds stay byte-identical until a value really changes.

**Non-Goals:**

- Changing how `Update.EbuildText` reads assignments. It only reports more of what it already sees.
- Correcting the seed floor `2.6.4` in the autolith spec. It is older than every retained ebuild, but no message depends on it.

## Decisions

### D1. The autolith messages

| Where | Text |
|-------|------|
| `src_configure`, host SBCL too old | `… (need >=dev-lisp/sbcl-${floor}[source])` |
| `bin/autolith-runtime`, after most failures | `Install dev-lisp/sbcl with USE=source; do not use bin/autolith-runtime --install.` |
| `bin/autolith-runtime`, no SBCL | `SBCL not found; set AUTOLITH_SBCL or install dev-lisp/sbcl.` |
| `bin/autolith-runtime`, different version | `SBCL is <actual>, packaged Autolith expects <expected>.`, followed by the advice to re-emerge `dev-util/autolith`, or to unset `AUTOLITH_SBCL` if it names another SBCL |
| Build, SBCL sources missing | `…; need USE=source on dev-lisp/sbcl` |

This is the text of 0.17.2 with two differences. `>=dev-lisp/sbcl` without a version is not a valid atom, so the second line has no operator. The advice for a different version is new: Autolith runs only with the version it was built with, so installing SBCL does not help. The `fail` function of the adapter takes the advice as an optional second argument, and prints the install line otherwise. The package's `script/bootstrap` already says to re-emerge.

Alternative: the exact old text. It keeps an invalid atom and the wrong advice.

### D2. Two revisions by hand, then `update`

`0.71.1-r4` and `0.79.1-r1` go into one overlay commit, because they share `files/`. Both need a new revision, because an installed file changes. They pass `smoke --type all` first, and the operator confirms the commit and the push.

Then `update autolith` writes 0.81.0 from `0.79.1-r1` and prunes that one. Its own gate builds and tests 0.81.0, native and prefix, before anything is published. A failure leaves a held unit and an unchanged overlay, so there is no rehearsal by hand. What is already known about 0.81.0 from its source:

- `relocate-images.py` accepts the tree.
- The launcher compares `sbcl --version` with `SBCL <sbcl.version>`, which fits the stamp that the ebuild writes.
- `sbcl-source-releases.sha256` is gone and `sbcl-bootstrap.sha256` is new. The payload is selected by removal, so it needs no edit.
- `qlfile.lock` only moves the references of three libraries.

Alternatives: running `update` first copies the broken messages. Writing 0.81.0 by hand skips the dependency archive that `update` builds and publishes.

### D3. The install check asks the recovery builder

`validate-install.lisp` already reads the path list from the packaged `script/build-recovery.lisp`, to tell two layouts apart. The same list decides about `sbcl-minimum.version`: listed means that the manifest entry and the file are required. Not listed means that the file may be there, and that a manifest entry for it is an error, so that a mixed state does not pass. Upstream lists the file in 0.71.1 and 0.79.1, and not in 0.81.0.

Today the check demands the entry whenever the file exists.

Alternative: dropping the check. It still protects both ebuilds that are published now.

### D4. The walk reports comments, function bodies and arrays

`Update.EbuildText` keeps three more facts from the walk that it already does: the range of each comment, the name and body range of each function, and the range between the parentheses of an array. Two functions use them:

- `mapCode` applies a change to the code in a scope, and leaves comments alone. The scope is the whole ebuild, some functions by name, or one array.
- `codeIn` returns that code. `arrayWords` splits the code of an array into words.

When the walk finds something that never ends, both return the existing error with the line. An array stays an error for everything that asks for a plain value.

In the prototype this adds 61 lines to the module and lets `Update.EbuildEdit` drop its own function finder, brace matching and comment rule. All 2,072 tests outside the property groups passed.

Alternatives: a second scanner for functions would repeat the rules for quotes and here-documents. Recording item 8 as a gap would leave D7 without a way to skip comments.

### D5. Dolt uses the runtime rewrite, without adding an atom

`Update.DependText` exports the part of `alignDependency` that changes existing atoms and returns nothing when there is none. `alignDependency` adds a `BDEPEND` in that case, as before. Gas Town turns it into the error `ebuild has no dev-db/dolt dependency atom`, because Dolt is an `RDEPEND` and a new `BDEPEND` would hide the problem.

`writeWindow` puts a new record above the first real `RDEPEND` assignment. The old rule took the first line that starts with `RDEPEND=`, which can be inside a quoted value. An existing record is still replaced in place, and further records are still removed.

The error names the file as in other packages: `dev-util/gastown-1.2.1.ebuild:25: cannot align … in RDEPEND: …`.

### D6. An upper bound is refused in one place

The function that already refuses blockers and patterns also refuses atoms with `<` and `<=`, with the reason `it is an upper bound`. The Python slot rewrite and Dolt share it. A bound is refused even when the new version satisfies it, because a person set it for a reason that the program cannot check.

Alternative: keeping a bound that still holds. That needs a version comparison for a case that no overlay ebuild has.

### D7. Python slot and source tag

- The slot rewrite aligns the atoms, then changes the words of the `PYTHON_COMPAT` array, then changes `/usr/bin/python<major>.<minor>` in the code of the whole ebuild. A script in a here-document is code, including its first line.
- After the change, each word of the array must be the wanted slot or a free-threaded one such as `python3_13t`. Any other word, or a missing array, is an error such as `cannot set PYTHON_COMPAT: python3_{12..14} is not a single slot`.
- The tag rewrite works on the value of the `SRC_URI` assignment. An ebuild without a tag URL there stays unchanged, as before.
- `ebuildNeedsUvBody` and `Smoke.Floors.pythonSlot` read the same array and the same assignment. The planner turns an unreadable array into a failed plan item, like other unreadable values.

A path in a quoted message still changes. `die "/usr/bin/python3.13 failed"` and `"${EPREFIX}/usr/bin/python3.13" -m pip` look the same to the walk.

Two comments in `cmake-language-server-0.1.11-r1` name `/usr/bin/python3.13`. They will be out of date once the slot changes. This follows the rule that comments stay. They are recorded here, and a later revision of that package can reword them.

### D8. Bun phases use the function bodies

`rewriteBunExactInvocations` changes the code of `src_compile` and `src_test`. `parseSrcCompileCd` reads the code of `src_compile`. Both can now return an error, which their callers pass on like the errors of other rewrites. When a name is defined twice, the walk reports both, and both are changed.

### D9. Gentoo files are read as bytes

`readGentooEbuilds` reads bytes, decodes UTF-8 and catches I/O errors for each file, like the reader for overlay ebuilds does. The reason joins the list of skipped ebuilds that `outdated` and `update` already report, in the form `dev-lang/go-1.9.ebuild: <reason>`, with the path once and without a line. An error while listing the package directory becomes the error that a missing directory gives today.

The reader does not depend on the locale any more. Overlay ebuilds were already read this way.

Alternative: replacing bad bytes. It could turn a damaged value into a valid one, and does not help with permissions.

### D10. Bun versions have at most three parts

One limit in the token check of `Update.Bun.Cache` goes from four to three and covers both parsers of `engines.bun`. The parser of `packageManager` had a check of its own, which looked only at the first three parts. It now uses the same one. The spec already says `X.Y.Z`, so it needs no delta. Stored check results need no new version, because no package states such a version.

### D11. The four big steps lose `workspace_indicator`

`hk` runs a step only when a changed file matches it. `workspace_indicator` makes the four steps depend on a changed file, so a clean tree skips them. The preflight has no such condition and always runs. Without the line, the four steps behave like the preflight, and the result cache decides whether they really run.

Measured with the real configuration and stub tools in a scratch repository:

| Case | Now | `hk check --all` in the recipe | Without `workspace_indicator` |
|------|-----|--------------------------------|-------------------------------|
| Clean tree, nothing recorded | Nothing runs | All steps run | The four steps run |
| Clean tree, recorded | Nothing runs | Reused | Reused |
| Commit right after a green check | All reused | ormolu and hlint run again | All reused |
| Clean tree, coverage fails | Passes | Not measured | Fails |
| Commit with only documentation, nothing recorded | The four steps run | Not measured | The four steps run |
| Commit with nothing staged, nothing recorded | Nothing runs | Not measured | The four steps run |

`--all` in the recipe breaks the rule that a commit after a green check reuses every step, because ormolu and hlint are recorded for each list of files. It also lints all 223 Haskell files after every edit, which takes a minute or more.

ormolu and hlint still skip on a clean tree. A commit checks both on what it contains, so this matters only for commits that bypassed the hook. `HK_CACHE=0 hk check --all` stays the final verification.

### D12. Tests

- Each fix has an example test that fails without it.
- Dolt joins the runtimes of the property "only atoms of the package change". It does not join "the final value has the new atom and all old ones", because it never adds one. A new property says that an ebuild without a Dolt atom is refused.
- The generator for atoms no longer makes `<=`. A new property over all runtimes says that a blocker, an upper bound or a pattern is refused with its line and atom.
- A property for `mapCode` says that comments stay, whatever the change does.
- Each new or extended property is broken once on purpose, and the result is recorded in tasks.md.

In the prototype, 5 of the 63 properties failed, all because they still expect `<=` to be rewritten.

## Risks / Trade-offs

- [0.81.0 fails for a reason that its source does not show] → The gate of `update` runs before publishing. The unit is held, and the two repaired revisions are already out.
- [Upstream releases a newer version meanwhile] → `outdated --refresh` shows the version before `update` runs. Its top-level files, recovery builder and licenses are compared with 0.79.1 first.
- [The new facts slow the walk down] → The existing test for long values, and the time of the suite before and after.
- [The walk is wrong about a function in some ebuild] → The rewrites are compared with the files on disk for every overlay ebuild, with unchanged and with new versions.
- [`update` refuses an ebuild that it changed before] → No overlay ebuild has an upper bound, a blocker or a pattern on a runtime, or an unusual `PYTHON_COMPAT`. README.md describes the errors.
- [A commit with nothing staged can take as long as the gate] → Only when no pass is recorded for that content. After a green `just check` it is reused.
- [`dev-util/codex` is missing in the comparison of old and new `outdated`] → GitHub's raw file server failed for it all day, and its update is broken for another reason. The other 46 packages give identical plans, see task 8.2.
- [An `HK_CACHE=0` run records nothing] → A plain `just check` before the commit records the passes.

## Migration Plan

1. Repair and publish the two autolith revisions, then run `update autolith`. Each commit and push in the overlay, and the publication of the 0.81.0 assets, waits for the operator.
2. Land the manager part. It does not depend on step 1 and can go on while a smoke test runs, but the smoke and update runs use a build without half-finished edits.

To roll back the manager part, revert its commit. In the overlay, a problem gets a new revision, because published versions are not rewritten.
