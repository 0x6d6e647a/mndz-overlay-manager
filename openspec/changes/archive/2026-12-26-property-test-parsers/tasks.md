# Tasks

Each group ends with `just test Unit` green. "Fails without the fix" is checked by running the new example test before the fix.

## 1. Starting point

- [x] 1.1 Compare the MODIFIED requirement in this change with its current text in `openspec/specs/runtime-lanes/spec.md`, and rebase it if it moved. Verify that only the phrase about `major.minor` differs and that `openspec validate property-test-parsers --strict` passes.
- [x] 1.2 If `src/`, `test/` or the package file changed since a687e28, run `just coverage` and correct the counts in the design. Otherwise note here that nothing changed.
  - Nothing changed since a687e28, so the counts in the design still hold.
- [x] 1.3 In a scratch copy of the unchanged code, store what the rewrites produce for every overlay ebuild of a `DepsAndAssets` package: once with its current values, and once with a raised runtime version. Verify that both sets have one file per ebuild and that the first set equals the ebuilds on disk, or list the differences here. The sets stay outside the repository.
  - 43 ebuilds in each set. The first set equals the ebuilds on disk, without a difference. The slot and keyword setters were stored for all 62 overlay ebuilds as well.

## 2. Groundwork for properties

- [x] 2.1 Set the default seed and 1,000 cases in `test/Main.hs` as in design D10. Verify that two runs of `just test Properties` print the same results, and that `--quickcheck-replay` and `--quickcheck-tests` on the command line win.
- [x] 2.2 Move the six existing properties into groups named "Properties" (design D12). Verify that `just test Properties` runs all six and nothing else.
- [x] 2.3 Add the recipe `just properties [cases]`. Verify that two runs print different seeds, that `just properties 5000` reports 5,000 cases per property, that a wrong argument is refused, and that a property broken on purpose can be repeated from the printed values.
- [x] 2.4 Add `test/fixtures/references/` with `generate.py`, the tables of design D11 and a README with tool versions and commands. Verify that a second run of the script gives identical files, that no file names a local path or a user, and that hk reruns the coverage step after a table changes.
  - hk was checked with a temporary copy of the git index that has the deletion of `test/Test/Properties.hs` staged. While that deletion is not staged, hk stores no pass at all.
- [x] 2.5 Describe in `CONTRIBUTING.md` the seed, the number of cases, how to repeat a failure, when to use the long run, how to add a property and how to refresh the tables. Verify that every command in the text runs as written.
  - The replay with 100,000 cases needed `TASTY_TIMEOUT=30m`: without it, 8 properties hit the time limit of 60 s for one test. The text has it now.

## 3. Ebuild assignments

- [x] 3.1 Add `Update.EbuildText` with the reader of design D1. Verify it with example tests for each scenario of "Assignments are read in every quoting form", and against `assignments.tsv`.
- [x] 3.2 Add the ebuild generator and the property that reading gives the written value, with `checkCoverage` for each form. Verify that restricting the generator to double quotes makes the property fail, and undo that.
- [x] 3.3 Move the readers that D1 names to the new module, and merge the two keyword readers. Verify that the old parsing code is gone, and that the reader refuses none of the overlay ebuilds and none of the Gentoo runtime ebuilds.
  - None of the 62 overlay ebuilds and 72 Gentoo runtime ebuilds is refused.
- [x] 3.4 Move the setters to it and let them return an error (design D2). Verify with example tests that fail without the fix: single-quoted, unquoted and commented `KEYWORDS` and `CRATES`, and `SLOT` on several lines.
- [x] 3.5 Find the place for new lines as in design D3. Verify with example tests for a wrapped `inherit`, an `inherit` inside an `if` block, a line that starts with `inherited`, and an ebuild without `inherit`.
- [x] 3.6 Pass the errors on in `OverlayWrite`, `GitMv` and the smoke planner. Verify that an unreadable overlay ebuild fails its package with file, line and variable, that the file is unchanged, and that another selected package still succeeds.
  - The check of the whole overlay before a commit reads the slot of `dev-lang/bun-bin` only when an ebuild has a floor on it. Otherwise an unreadable slot there would stop packages that do not need it.
- [x] 3.7 Add the setter properties of design D12. Verify that each of them runs over every setter.
- [x] 3.8 Compare with the first stored set of task 1.3. Verify that all files are identical.
  - All 43 ebuilds are identical, and so are the slot and keyword results for all 62.
- [x] 3.9 Describe the refusal in `README.md` where it covers `update`. Verify that the wording matches the message that the program prints.

## 4. Dependencies in ebuilds

- [x] 4.1 Add the tokenizer of design D4 with the property that printing gives the same text. Verify it over the dependency values of all overlay ebuilds too.
  - The 342 dependency values of those ebuilds give the same text.
- [x] 4.2 Change the Go, Node, SBCL and Bun rewrites, and their checks, to atoms. Verify with example tests that fail without the fix: `go-bootstrap`, a comment, the autolith message, `[npm,ssl]`, and a refused blocker and version pattern. Verify that a second `update` with a kept USE flag finds nothing to do.
- [x] 4.3 Add a missing dependency as in design D4. Verify with bash that the final `BDEPEND` has the old and the new atoms, and store those cases in `assignments.tsv`. Verify that a `BDEPEND` only inside an `if` block is refused.
- [x] 4.4 Read dependencies in `Update.AtomClosure` through the new module and expand variables of the same ebuild. Verify the two scenarios of the delta, that a provider named only through `${COMMON_DEPEND}` is not pruned, and that a value of 32,000 characters is read in under 0.1 s.
- [x] 4.5 Add the properties for rewrites and for the dependency reader, and test against `atoms.tsv`. Verify that every difference from Portage is one that the design names.
- [x] 4.6 Compare with the second stored set of task 1.3. Verify that only the messages in the autolith ebuilds differ, and list them here.
  - Only lines in messages differ: `autolith-0.71.1-r3.ebuild` lines 90, 106, 148 and 640, and `autolith-0.79.1.ebuild` lines 103, 119, 161 and 553. They keep the version they have.

## 5. Python slots

- [x] 5.1 Compare whole versions in `requires-python` as in design D5. Verify against `requires-python.tsv`, and with an example test for each row of fault 6.
  - Named differences in the test: `===` is refused, because it compares text. `>=X.*` and `<X.*` are not in PEP 440, but uv reads them, so they mean `>=X` and `<X`.
- [x] 5.2 Keep a stable and a testing version for each arch in the slot inventory, and use them in the lanes, the probe order and the recorded slot. Verify each scenario of the two new requirements in the `runtime-lanes` delta, for Uv and for Pdm.
- [x] 5.3 Drop all pre-releases of Python. Verify with the file names in the Gentoo tree of this host that the tilde ceiling is a final version.
  - The amd64 tilde ceiling was `3.16` (only alphas) and is now `3.15`.
- [x] 5.4 Skip unreadable Gentoo ebuilds and report them (design D6). Verify that `outdated` prints one warning with file, line and variable and exits with `0`, and that an unreadable overlay `bun-bin` ebuild fails the packages that need it.
- [x] 5.5 Give the Pdm packer the version of the chosen slot. Verify both scenarios of "A build backend supports the slot's Python version", and that the builder's existing tests pass.
- [x] 5.6 Raise the version of the check cache document to 2. Verify that a stored document of version 1 is ignored and written again.
- [x] 5.7 Add the `requires-python` properties of design D12.
- [x] 5.8 Describe in `README.md` which Python version decides, and the new warning. Verify that the text matches the program's output.
- [x] 5.9 Run `outdated` for `dev-util/codex-as-mcp` and `dev-util/cmake-language-server` with the old and the new program. Verify that slots, lanes and offered versions are the same. This reads from GitHub, and writes nothing to the overlay.
  - Slots, lanes, versions and keywords are the same for both packages. Only the recorded tilde ceiling differs, `3.16` before and `3.15` now, because of 5.3.

## 6. Build requirements

- [x] 6.1 Replace the scanner with toml-parser (design D7) and delete its helpers. Verify against `pyproject.tsv`, and with example tests for a header with spaces, dotted keys, an inline table, a quoted key, the table name inside a string, and a broken document.
- [x] 6.2 Let the errors of both packers name the project or the distribution. Verify with one builder test each for Uv and Pdm that nothing is published.
- [x] 6.3 Read `pyproject.toml` of every source distribution in the two published deps archives with the old and the new code. Verify that the results are the same, or list the differences here.
  - 87 files: 86 in the archive of `codex-as-mcp` 2026.6.29.1, 1 in that of `cmake-language-server` 0.1.11. Old and new code give the same requirements for all of them, and none is refused. Five more source distributions have no `pyproject.toml`.
- [x] 6.4 Add the property that a document with the table never gives the fallback.

## 7. Versions, conditions and small readers

- [x] 7.1 Keep numbers that do not fit as text (design D8). Verify the scenario with twenty digits for a component and for a revision.
- [x] 7.2 Test the order against `versions.tsv`, with trailing and leading zeros named as intended differences, and add the version properties. Verify that `1.0` equals `1.0.0` and that both tags of dolt still give one version.
- [x] 7.3 Accept the three `cfg` forms of design D9. Verify against `cfg.tsv`, and with the two scenarios of the delta.
- [x] 7.4 Remove terminal escape sequences from the pdm report, and only known markup. Verify that a styled `uvicorn[standard]` keeps its extra, and that the captured reports give the same result as before.
  - The extra stays while the markup is removed. The name is read without it afterwards, from styled and plain reports alike, because the lock lists extras apart. Known markup is what pdm writes: the styles of its theme, `bold` and closing tags.
- [x] 7.5 Refuse a freeze line with other text. Verify that all captured freeze files still parse.
- [x] 7.6 Add the remaining properties of design D12: conditions, freeze, pdm report, Manifest records, normalized names. Test the engine ranges against `engines.tsv`, with refused ranges allowed and wrong ones not.
  - The table showed one more fault: `1.2.3.4` was read as a minimum, and npm calls it invalid. It is refused now (fault 17). Of the 45 ranges, 19 are read, all like npm.

## 8. Final checks

- [x] 8.1 Break each function of design D12 once on purpose. Verify that a property fails each time, record the edit and the property here, and verify with `git diff` that every edit is reverted.
  - The edits were made in scratch copies of the repository, so nothing had to be reverted in the working tree. Each line gives the edit and the properties that failed.
    - Assignment reader: read single quotes like double quotes → "reading gives the value that was written".
    - Setters: drop the comment behind the assignment → "only the assignment changes", all seven setters.
    - Setters: write the value without quotes → "reading back gives what was set" and "a second run changes nothing" for `KEYWORDS`, "only the assignment changes", "a new assignment leaves the other lines alone".
    - Setters: write the assignment again when the value is the current one → "setting the current value changes nothing", six setters. `CRATES` is only ever set to nothing, which the edit left alone.
    - Setters: add a line at the end on each run → "a second run changes nothing", all seven setters.
    - Runtime rewrites: compare only the start of the package name → "only atoms of the package change", all five runtimes.
    - Runtime rewrites: put a new `BDEPEND` above the existing one → "the final value has the new atom and all old ones", all five runtimes.
    - Dependency reader: ignore references to variables → "every overlay package is found or the text is refused".
    - Dependency tokenizer: print one space for every gap → "printing tokens gives the same text".
    - `requires-python`: check only the first clause → "a specifier holds when each clause holds".
    - `requires-python`: treat `!=X.*` like `==X.*` → "!= is the opposite of ==".
    - `requires-python`: compare only the major version for `~=` → "~=X.Y is >=X.Y,==X.*".
    - Versions: no zero padding on one side → "the order is transitive" and "comparing the other way round gives the opposite". At first neither failed, because the generator almost never made pairs like `1` and `1.0`. It makes short versions now.
    - Versions: let large numbers wrap → "a rendered version has the numbers of the text".
    - Versions: compare only two components → no property failed, only the table of Portage. The result is still an order, so no law about order can see it.
    - Build requirements: fall back to setuptools for a header with spaces → "a build-system table is always found".
    - Conditions: evaluate `all` like `any` → "conditions follow the rules of not, any and all".
    - uv freeze: skip lines that cannot be read → "each freeze line is one entry or an error".
    - pdm dry run: keep escape sequences → "styling does not change the report".
    - Manifest: remove records whose name only starts alike → "exactly the named records are removed".
    - Names: keep empty parts between separators → "separators and case do not matter in a name".
- [x] 8.2 Run `just properties` with three seeds. Verify that all pass. For a failure, fix the fault, add an example test and a row to the fault table.
  - Seeds 949488203, 2346883255 and 1423316049, with 100,000 cases for each of the 63 properties. All passed, in about 12 minutes with the three runs side by side. No new fault.
  - Later `checkCoverage` was added to more properties. Two further runs with 100,000 cases, with seed 509359295 and from the replay value in `CONTRIBUTING.md`, passed as well.
- [x] 8.3 Run the gate's coverage twice. Verify that the property tests add no difference: the spread is not larger than the 20 expressions and 1 alternative of the suite without them. Record both counts here.
  - First run: 84146 of 96847 expressions and 6559 of 8487 alternatives. Second run: 84140 and 6559. That is a spread of 6 expressions and 0 alternatives.
  - The gate run of 8.5 gave 84133 and 6557, so the spread over three runs is 13 expressions and 2 alternatives, one alternative more than the suite had before. To see whether the properties cause it, the coverage build ran them alone three times: they reached the same 13,209 places each time. The unit tests without them differed by up to 5 places, 4 of them in `CLI.Jobs`, which this change does not touch.
- [x] 8.4 Raise the floors in `.config/coverage.floors` if the gate asks for it. Verify that no floor is lower than before and that no exception was added.
  - The gate asked for 86.5 (from 86.0) and 77.0 (from 76.0). The floor for each module stays at 60.0. No exception, excluded module or unscored module was added.
- [x] 8.5 Run `just format`, then `HK_CACHE=0 hk check --all`, because `just check` skips most steps on a clean tree. Verify that every step runs and passes, that `.config/stan.toml` and `.config/weeder.toml` are unchanged, and that the time of the suite grew by less than 3 s.
  - Every step ran and passed in 2 min 1 s, and formatting changed nothing. The two files are unchanged. The suite took 14.0 s before and 16.7 s after (medians of six runs each, in turn): 2.7 s more by median and 3.0 s (2.97) by mean.
- [x] 8.6 Fill in the design for the later session: the "After" column, what happened to each fault, which laws found something and which did not, the measured coverage noise, and whether QuickCheck was enough. Verify the numbers against `coverage/summary.json`.
  - The numbers are those of `coverage/summary.json` after the first run of 8.3. Later runs differ by the noise recorded there.
- [x] 8.7 Run `openspec validate property-test-parsers --strict`, and check that the design and the deltas still describe the code. Verify that `git status --short` shows no leftover of temporary edits.
  - The change is valid. The proposal lists all changed modules now, and the delta for `test-coverage` says that `checkCoverage` can run more cases. The deliberate faults and the changed table are gone, and nothing is staged.

## Workflow follow-up

- At archive, sync the deltas into the living specs. `ebuild-assignments` is new and brings its own Purpose.
- In the overlay, remove the version from the messages in the autolith ebuilds that name `dev-lisp/sbcl`, and repair the garbled one. This is a new revision of a published ebuild, so ask the user first.
- Take the summary, the fault table and the law table back to the planning session.
