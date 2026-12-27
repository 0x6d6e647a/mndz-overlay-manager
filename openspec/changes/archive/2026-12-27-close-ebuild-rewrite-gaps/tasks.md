# Tasks

Overlay paths are in the sibling `mndz-overlay` repository, under `dev-util/autolith/`. Groups 2 to 7 end with `just test Unit` green. "Fails without the fix" is checked by running the new example test before the fix. Group 1 and groups 2 to 7 do not depend on each other, but the smoke and update runs of group 1 use a build without half-finished edits.

## 1. Autolith

- [x] 1.1 Confirm the starting point. Verify that both repositories are clean and match their upstreams, apart from this change, and that `just run outdated --refresh autolith` lists the newest release. Record that version here.
  - Result: `outdated`, run by the operator on 2026-12-27, lists 0.81.2 for autolith, which is also the newest upstream tag. The old and the new program print the same lines for it.
- [x] 1.2 Rename `autolith-0.71.1-r3.ebuild` to `-r4` and `autolith-0.79.1.ebuild` to `-r1` with plain `mv`, and set the five texts of design D1. Stage nothing, because `gencache` commits what is staged. Verify for both ebuilds that:
  - `bash -n` passes, and only the messages, the `fail` function and its call for a different version changed
  - no message contains an SBCL version, and Portage accepts the atom of the first message with a real floor
  - the adapter, extracted from the ebuild and run with a stub `sbcl`, prints the right advice for no SBCL, for a different version and for a missing script, and exits nonzero each time
- [x] 1.3 Let `files/validate-install.lisp` decide by the recovery builder's list (design D3). Verify with scratch copies of the installed 0.79.1 share and manifests that:
  - an unchanged copy passes, and so does one with neither the listed path nor the manifest entry
  - a listed path without the entry fails, and an entry without the listed path fails, each with a message that names the entry
  - the recovery builder of the newest release is read without an error
- [x] 1.4 Regenerate the package's md5-cache entries without staging or committing anything. Verify that the new revisions replace the old ones and that the Manifest is unchanged.
- [x] 1.5 Run `just run smoke --type all autolith`. Verify that native and prefix pass every check for `0.71.1-r4` and `0.79.1-r1`, and that the installed adapter has the new text. Record the run IDs here.
  - Result: run as two concurrent runs with a build of 560eef4, native `20261226T230152-0800-1179800.ba28` and prefix `20261226T230533-0800-1195781.b4b2` (without the compile cache). All 12 checks passed for both revisions in both. The adapter that `0.79.1-r1` installed in the prefix is byte-identical to the text in the ebuild. `0.71.1-r4` has the same text, and its installed file was not read.
- [x] 1.6 After the operator confirms, commit both revisions and `files/` as one signed commit, and push it. Verify the signature, the list of paths, and that the branch matches its upstream.
  - Result: overlay commit 272a817, good signature, only the autolith ebuilds, `files/validate-install.lisp` and the md5-cache entries. `master` matches its upstream.
- [x] 1.7 Compare the newest release with 0.79.1: top-level files, recovery builder, `qlfile.lock` and licenses. Verify that `files/relocate-images.py --check` accepts its tree, and record every difference that needs an edit here. Expected for 0.81.0: none.
  - Result: 0.81.0 against 0.79.1 needs no edit. `sbcl-source-releases.sha256` is gone and `sbcl-bootstrap.sha256` is new. The recovery builder requires the pinned runtime instead of the minimum one, and no longer records `sbcl-minimum.version`. `qlfile.lock` moves the references of `cl-llm-provider-api`, `org-templater` and `autolith-protocol`. Both `LICENSE` files and `script/stage-aui-licenses.lisp` are the same. No removed file is named by the ebuild or `files/`. `relocate-images.py --check` exits 0.
  - Result: upstream released 0.81.1 and 0.81.2 during the work, so `update` takes 0.81.2. Compared with 0.81.0, the recovery builder is the same, `qlfile.lock` has new commits of `cl-llm-provider-api` and `autolith-protocol`, and new source files are listed in `autolith.asd`. License files, `script/stage-aui-licenses.lisp` and `sbcl.version` are the same as in 0.79.1. `relocate-images.py --check` accepts the tree. No edit is needed.
- [x] 1.8 After the operator confirms, run `just run update autolith`, or have the operator run it if signing needs their terminal. Verify that:
  - the new ebuild differs from the donor only in its `# Upstream commit:` line and in values that `update` sets
  - no message in it names an SBCL version
  - the native and prefix gates pass every check
  - the assets release exists, the version and prune commits are signed and pushed, and no autolith unit is held
  - Result: run by the operator on 2026-12-27, for 0.81.2. The ebuild differs from `0.79.1-r1` only in its `# Upstream commit:` line. No message names an SBCL version. All 12 checks passed for 0.81.2 and for `0.71.1-r4`, native and prefix. The assets release exists, all commits have a good signature and are pushed, and no autolith unit is held.
- [x] 1.9 Record the published revisions, commits and run IDs here and in the design's tables. Verify them against `git log` of the overlay.
  - Result: overlay 272a817 (`0.71.1-r4`, `0.79.1-r1`), f501bd5 (0.81.2) and 49357f2 (prune of `0.79.1-r1`), assets b6338b2. Smoke runs `20261226T230152-0800-1179800.ba28` and `20261226T230533-0800-1195781.b4b2`, update run `20261227T112203-0800-1421563.b7f5`.

## 2. One walk for comments, functions and arrays

- [x] 2.1 In a scratch copy of the unchanged code, store what the rewrites for Go, Node.js, SBCL, Bun, Python and Dolt give for every overlay ebuild: once with its current values and once with raised ones. Verify that the first set equals the ebuilds on disk. The sets stay outside the repository.
- [x] 2.2 Let `Update.EbuildText` report comments, function bodies and arrays, and add `mapCode`, `codeIn` and `arrayWords` (design D4). Verify with example tests for:
  - a comment that names a function, and a function inside quotes and in a here-document
  - `${v#v}`, a quoted `}`, both spellings of a function definition, and a comment inside `$( … )`
  - an array on one line, on several, with a comment inside and with one behind it
  - an ebuild with a quote that is never closed, which is an error with its line
- [x] 2.3 Add the property that comments stay whatever `mapCode` does (design D12). Verify that treating comments as code makes it fail, and undo that.
- [x] 2.4 Verify that the existing tests of the module pass unchanged, including the one for long values, and that an array is still an error for a caller that asks for a plain value.

## 3. Runtime atoms

- [x] 3.1 Refuse upper bounds in `Update.DependText` (design D6). Verify with example tests that fail without the fix: `<` and `<=` for Go, one that the new version satisfies, and one on `dev-lang/python`.
  - Result: without the guard, all four cases fail.
- [x] 3.2 Take `<=` out of the atom generator, and add the property that a blocker, an upper bound or a pattern is refused with line and atom. Verify that it runs over all runtimes, and that dropping the new guard makes it fail.
  - Result: without the guard, the property fails for Go, Node.js, SBCL, both Bun forms and Dolt.
- [x] 3.3 Let Gas Town change its Dolt atom through `Update.DependText`, and delete `rewriteDoltLine` (design D5). Verify with an example test for each scenario of the `gastown-dep-gates` delta, each failing without the fix, and that errors name the ebuild file.
  - Result: with the old line rewrite, the tests of all four scenarios fail. Two of them also run up to the write, and show that no ebuild is written.
- [x] 3.4 Put a new window record above the first real `RDEPEND` assignment. Verify with example tests that fail without the fix: `RDEPEND=` in a comment above the real one, and inside a quoted value.
  - Result: the test with a quoted value fails without the fix. The one with a comment passed before too, because the old rule looked at the start of a line and a comment starts with `#`. It stays as a guard.
- [x] 3.5 Add Dolt to the runtimes of "only atoms of the package change", and add the property that an ebuild without a Dolt atom is refused. Verify that putting the old line rewrite back makes the first one fail, and that adding a missing atom makes the second one fail. Undo both and record them here.
  - Result: with the old line rewrite, "only atoms of the package change" fails for Dolt, and so does the property about a missing atom. With `alignDependency`, which adds an atom, only the second one fails. Both were done in a copy of the tree.
- [x] 3.6 Describe the refused upper bound in `README.md`, next to blockers. Verify that the wording matches the message that the program prints.

## 4. Python slot and source tag

- [x] 4.1 Change only the array, the atoms and the paths outside of comments when the slot moves (design D7). Verify with example tests that fail without the fix: a comment and a message that name `python3_12`, and a path in a comment. Verify that `python3_13t` stays and that the first line of a script in a here-document changes.
  - Result: `testSlotMentions` and `testInterpreterMentions` fail without the fix, and so does the full path of both Python packages, whose ebuild now has such comments.
- [x] 4.2 Refuse a `PYTHON_COMPAT` that is missing or has another kind of word. Verify with example tests for `python3_{12..14}`, `pypy3` and an ebuild without the array that the error names the ebuild and the word, and that nothing is written.
  - Result: shown for Uv and Pdm on the full path: the error names ebuild and word, and the package directory is unchanged.
- [x] 4.3 Set the tag in the value of `SRC_URI`. Verify with an example test for Uv and one for Pdm that fail without the fix: the old URL in a comment above `SRC_URI`.
- [x] 4.4 Let `ebuildNeedsUvBody` read the array and `SRC_URI`. Verify with example tests that fail without the fix: the wanted slot only in a comment, and the wanted tag only in a comment.
  - Result: shown through the status that `outdated` reports, for Uv and Pdm.
- [x] 4.5 Let `Smoke.Floors.pythonSlot` read the array. Verify that an array on several lines gives its slot, which fails without the fix, and that an array that is never closed becomes a failed plan item.
  - Result: the plan now reads the array before `CRAFT_LANGS`, so the error names `PYTHON_COMPAT`.
- [x] 4.6 Describe the refused `PYTHON_COMPAT` in `README.md`. Verify that the wording matches the message that the program prints.

## 5. Bun

- [x] 5.1 Find the Bun commands and the compile directory in the real functions, and delete `ebuildFunctionBody`, `mapEbuildFunctionBody`, `splitMatchingBrace` and `rewritePhaseLine` (design D8). Verify with an example test for each scenario of the new requirement in the `bun-deps-assets` delta, each failing without the fix, and that both callers pass on an error with the ebuild's name.
  - Result: all scenarios fail without the fix. The layout check passes the error on with the ebuild's name. The write does too, but an earlier rewrite of the same ebuild already stops there, so that test passed before.
- [x] 5.2 Refuse Bun versions with four parts (design D10). Verify with example tests for `engines.bun` and `packageManager` that `1.2.3.4` is refused, and that `1.2.3`, `v1.2.3` and `>=1.2.3` are read as before.
  - Result: `packageManager` had a check of its own, which took any number of parts. It now uses the same check, see design D10.

## 6. Unreadable Gentoo files

- [x] 6.1 Read Gentoo runtime ebuilds as bytes and skip those that cannot be read (design D9). Verify with example tests that fail without the fix, for a file with the byte `0xFF` and for one that cannot be opened: the other versions count, and one warning names the file once and gives a reason. Verify the first case with `LC_ALL=C` too.
  - Result: both cases also pass with `LC_ALL=C`.
- [x] 6.2 Turn an error while listing the package directory into the error for the packages that need the runtime. Verify with an example test that it names the directory, and that another selected package still succeeds.
- [x] 6.3 Extend the paragraph about Gentoo ebuilds in `README.md`. Verify that the text matches the program's output.

## 7. `just check` on a clean tree

- [x] 7.1 Remove `workspace_indicator` from the build, coverage, stan and weeder steps in `.config/hk.pkl`, and say in a comment why it must not come back (design D11). Verify with stub tools in a scratch repository, for a clean tree with and without recorded passes, a failing coverage step on a clean tree, and a commit right after a green check.
  - Result: all cases of the table in design D11 were repeated with the final file. Before the change, a clean tree with a failing coverage step passed.
- [x] 7.2 Describe the clean tree in `CONTRIBUTING.md`: which steps run, that ormolu and hlint look at changed files, that `hk check --all` covers all files, and that a commit with nothing staged runs or reuses the four steps. Verify that each command in the text runs as written, and that `AGENTS.md` is still right.
  - Result: after `hk check --all`, a commit ran ormolu and hlint again and reused the other four. `AGENTS.md` needs no change.

## 8. Final checks

- [x] 8.1 Compare the rewrites with the sets of task 2.1, on the ebuilds that were stored. Verify that the set with current values is identical, and that the set with raised values differs only in the comments of `cmake-language-server`.
  - Result: the set with current values is identical. In the set with raised values, only the two comments of `cmake-language-server` differ in the rewritten files. Two other differences are intended: errors about Dolt name the ebuild, and the Python rewrite refuses the ebuilds without `PYTHON_COMPAT`, which the program never gives it.
- [x] 8.2 Run the old and the new program with `outdated` for all packages. Verify that both offer the same versions and print the same warnings, and that neither writes to the overlay.
  - Result: compared on 2026-12-27 for 46 of the 47 packages that have an upstream check. Both programs printed the same versions and stored the same plans. Exit status and warnings were the same, apart from HTTP 503 errors, and the overlay was unchanged.
  - Exception, accepted by the operator: `dev-util/codex` was not compared. `raw.githubusercontent.com` answered with HTTP 503 in every run of the day. The package has been broken for a while for reasons outside of this change, first of all pycargoebuild.
- [x] 8.3 Run `just properties` once. Verify that all properties pass. For a failure, fix the fault and add an example test.
  - Result: all 72 properties passed with 100,000 cases each, seed 1932268997.
- [x] 8.4 Raise the floors in `.config/coverage.floors` if the gate asks for it. Verify that no floor is lower than before, and that no exception, excluded module or unscored module was added.
  - Result: the gate asks for no raise. `.config/coverage.floors` is unchanged.
- [x] 8.5 Run `just format`, then `HK_CACHE=0 hk check --all`. Verify that every step runs and passes, that `.config/stan.toml` and `.config/weeder.toml` are unchanged, and that the test suite did not get noticeably slower.
  - Result: every step ran and passed: 1739 Unit and 449 Integration tests. The Unit group had 1697 tests before. On the same machine it took 26.6 s before and 28.0 s now.
- [x] 8.6 Fill in the "After" columns of the design: every item, every place that the search found, coverage, floors and the published autolith revisions. Verify the numbers against `coverage/summary.json` and the overlay.
  - Result: every cell is filled. The coverage numbers are those of `coverage/summary.json` after the last `just check`, and the autolith revisions match the overlay.
- [x] 8.7 Run `openspec validate close-ebuild-rewrite-gaps --strict`, and check that the design and the deltas still describe the code. Verify that `git status --short` shows no leftover of temporary edits.
  - Result: valid. Design and deltas were read against the code. `git status` shows only the files of this change, and no code changed after the last green `just check`.

## Workflow follow-up

- Archive with the deltas synced, for example with `/mndz-openspec-finish close-ebuild-rewrite-gaps`.
- Take the design's tables back to the planning session. The next change is about tests for `Update.Apply.Materialize`.
- The asset URL rewrites and the two comments in `cmake-language-server` stay open.
