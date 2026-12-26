# Design

## Context

See proposal.md for the motivation. All numbers are from a687e28. They come from scratch copies of the repository and from the reference tools on this host: `packaging` 26.3, `tomllib` of Python 3.14.10, Portage 3.0.83, bash 5.3.20, rustc 1.99.1, and the `semver` module that ships with npm.

Facts that shape the approach:

- `Update.EbuildEdit` and four other modules find the end of an assignment about 15 times, each with its own rules. Most of the rewrites are `Text -> Text`, so they cannot report a problem. `writeOverlayEbuild` and its callers can already fail one package.
- All 62 overlay ebuilds and all 62 keyworded Gentoo runtime ebuilds put `KEYWORDS` in plain double quotes. 26 Rust ebuilds have a comment after `SLOT`, and 7 runtime ebuilds assign `SLOT` more than once. `python-3.14*` has its `KEYWORDS` indented inside an `if`.
- The Python slot inventory reads the full version of each ebuild from its file name and then drops it.
- Slot `3.14` holds `3.14.10_p1` (stable) and `3.14.11` (testing). `3.16.0_alpha3` is `~amd64`, so slot `3.16` is the tilde ceiling at a687e28.

### Summary for later sessions

The last column is filled in during implementation.

| Topic | Before | After |
|-------|--------|-------|
| Coverage | 82499 of 95410 expressions (86.46%), 6432 of 8439 alternatives (76.21%) | 84146 of 96847 expressions (86.88%), 6559 of 8487 alternatives (77.28%) |
| Floors | 86.0, 76.0, 60.0 per module | 86.5, 77.0, 60.0 per module, no new exception |
| Property tests | 6, random seed, 100 cases | 63, fixed seed, 1,000 cases |
| Time of the suite | 12 to 17 s; median 14.0 s on the day of the comparison | Median 16.7 s, so 2.7 s more (3.0 s by mean) over six runs each, in turn. The properties take most of it, and the rewrites of runtime atoms cost the most |
| Coverage noise from properties | none measured for the 6; see "Seed and coverage noise" | None: the properties alone reach exactly the same places in three runs. The whole suite differs by 13 expressions and 2 alternatives over three runs of the gate, from tests that depend on timing, such as those of `CLI.Jobs` |
| Was QuickCheck enough? | First impression below | Yes for these parsers, together with the tables. See below |

First impression from the scratch work:

- Generated inputs found faults quickly. The keyword fault showed up with 20 of 20 seeds, after at most 9 cases, and shrank to four lines.
- The choice of law mattered more than the number of cases. "A second run changes nothing" never found the keyword fault. Only "the other lines stay the same" and the comparison with bash did.
- Most faults came from comparing with a reference, which QuickCheck cannot do by itself in a suite without Python and Portage. The stored tables cover that part, but they do not grow with the number of cases.

At the end, this held, with some additions:

- The laws paid off most while new code was written. They found a fault in the first tokenizer after two cases. After that, five long runs with 100,000 cases for each of the 63 properties (31.5 million cases) found nothing more.
- The tables found one more fault that was there before (17), and one break on purpose that no law can see: comparing only two version components still gives an order.
- Breaking each function on purpose was worth its time. It showed that one generator was too weak, which a green run cannot show.
- Fixed inputs keep the coverage counts still, so the gate can have properties without noise.
- What QuickCheck did not cover: code with state or many steps, such as the materialize flow. That is the next question, not a gap of this change.

### Faults

Faults 1 to 15 and 17 are fixed, and each has an example test that fails without the fix. The test for fault 15 measures the time. Fault 16 is intended and is written down in the `ebuild-version` spec.

"Silent" means that no message appears. "Triggered" says whether a current package runs into it.

| # | Fault | Effect | Triggered | Handled |
|---|-------|--------|-----------|---------|
| 1 | Setting keywords, crates or the slot damages the lines below an assignment that is single-quoted, unquoted, or closed on a line with a comment | Silent, wrong ebuild | No | D1, D2 |
| 2 | A runtime rewrite changes every text that starts with the package name: other packages, comments and messages. A blocker `!<dev-lang/go-1.2` becomes `!>=dev-lang/go-1.26.5:=` | Silent, wrong ebuild | **Yes**: a message in all autolith ebuilds since 0.21.4 reads `>=dev-lisp/sbcl-2.6.10:=[source]-${floor}[source]` | D4 |
| 3 | A new `BDEPEND` is placed above an existing one, which overwrites it | Silent, missing dependency | No | D4 |
| 4 | USE flags on the Node atom are lost: `[npm,ssl]` becomes `[npm]` | Silent, wrong ebuild | No | D4 |
| 5 | New lines land inside a wrapped `inherit` or an `if` block, and `inherited=1` counts as `inherit` | Silent, wrong ebuild | No | D3 |
| 6 | `requires-python` is compared by `major.minor`: `~=3.10`, `!=3.13.4`, `>3.12`, `<=3.13`, `==3.13`, `==3.*` and `!=3.*` are wrong | Silent wrong slot for Pdm. For Uv an older slot, a skipped version, or a failed sync | No | D5 |
| 7 | `[ build-system ]`, dotted keys and inline tables are missed, a quoted key fails, and a `[build-system]` line in a string is taken for the table | Silent, setuptools packed instead | No | D7 |
| 8 | Dependencies named through a variable of the ebuild are not seen | Silent, a needed version can be pruned | No | D4 |
| 9 | An alpha of Python counts as a slot | An alpha can be recorded when nothing else fits | It is the ceiling, but is never chosen | D6 |
| 10 | `KEYWORDS` on several lines or with a comment is misread, and `RUST_MIN_VER` with a comment is not read | Needless rewrites, skipped smoke runs | No | D1 |
| 11 | `cfg(any(unix,))`, `cfg(true)` and `cfg(false)` cannot be evaluated | A release can be held back, with a message | No | D9 |
| 12 | A version number of 2^64 or more wraps: `18446744073709551616.1` becomes `0.1` | Silent, wrong version | No | D8 |
| 13 | pdm names inside colour codes are misread | Wrong name, then a failure | Not seen in captured output | D9 |
| 14 | Text after the version in the uv freeze output becomes part of the version | Failure with an unclear message | No | D9 |
| 15 | Reading a dependency value takes time that grows with the square of its length: 0.1 s for 4,000 characters, 8 s for 32,000 | Slow | No, the longest real value has 733 | D4 |
| 16 | `1.0` equals `1.0.0`, and `2026.01.05` becomes `2026.1.5` | Intended, or a 404 at download | dolt has both `v1` and `v1.0.0` | Documented, D8 |
| 17 | An `engines` range with four numbers, such as `1.2.3.4`, is read as a minimum. npm calls it invalid | A floor that no Node version has | No | D9 |

No differences: `normalizeName` (3,000 names), `removeDistRecords` (5,000 Manifests), the engine ranges apart from fault 17 (874 of 6,000 generated ranges are read, all like npm; the rest are refused), and the Cargo conditions apart from fault 11 (8,000). `parseSshDashG` was right on 7 outputs checked by hand.

### Seed and coverage noise

Measured with ten draft properties over the affected parsers, added to one run of the suite without properties:

| Runs | Spread in expressions | Spread in alternatives |
|------|-----------------------|------------------------|
| Suite without properties, 3 runs | 20 | 1 |
| 100 cases, 20 random seeds | 15 | 4 |
| 1,000 cases, 10 random seeds | 3 | 2 |
| 100 cases, the same seed 3 times | 0 | 0 |

The drafts added about 330 expressions and 58 alternatives. They took 0.07 s with 100 cases and 0.5 to 0.9 s with 1,000.

## Goals / Non-Goals

**Goals:**

- Every law names the function it checks, and breaking that function makes a property fail.
- One place decides what an assignment is and one place decides what a dependency atom is. Reading, checking and rewriting use the same ones.
- The current overlay stays as it is until a value really changes.

**Non-Goals:**

- Expanding variables, except to find dependencies.
- Reading array assignments (`GIT_CRATES`, `PYTHON_COMPAT`) with the new reader.
- A property for `parseSshDashG`. It showed no fault, and exporting it only for a test would widen the module's interface.
- Rewriting `SRC_URI` differently. Only the way it is found and delimited changes.

## Decisions

### D1. A new module, `Update.EbuildText`, finds assignments

It goes into `other-modules`. For a variable name it returns each assignment with its operator (`=` or `+=`), the raw value, its place in the text, the line range and the form of quoting, or an error with the line. A comment after it lies outside of that place, so a setter leaves it alone. It walks the text once and knows about quotes, escapes, comments, here-documents and function bodies, so a line inside any of those is never taken for an assignment. Assignments inside `if` blocks count, because `dev-lang/python` needs that, and carry a flag that says so.

An array, a value made of joined parts, and an open quote are errors, but only when the caller asks for that variable. When a variable is assigned more than once, callers keep using the first one, as before.

These move to it: `parseKeywordsLine` and `parseKeywordsField` (which become one function), `setKeywords`, `parseEbuildSlot`, `setSlotField`, `cratesAssignmentInner`, `ensureEmptyCrates`, `parseQuotedAssignment`, `replaceQuotedAssignment`, `ensureQuotedAssignment`, `parseRustMinVerFromEbuild`, `ensureRustMinVer`, `splitSrcUriAssignment`, `pyverAssignment`, `ebuildAssetsRev`, the `CRAFT_LANGS` readers, and `extractDependAssignments`.

Alternatives: fixing only the three damaging rewrites leaves the other readers with faults 8 and 10. Asking bash or Portage for the values needs a process for each read, and it returns expanded values without their position.

### D2. Rewrites return an error, and the write path passes it on

The rewrites in `Update.EbuildEdit` become `Either Text Text`. `Update.Apply.OverlayWrite` and `Update.Apply.GitMv` already turn such an error into a failure of that package, before anything is written. The error reads like `dev-util/foo-1.2.ebuild:14: cannot read KEYWORDS: text after the closing quote`.

For readers, the caller decides:

- An overlay ebuild that cannot be read fails its package. In `smoke`, it becomes a failed plan item, like a missing Python slot does.
- A Gentoo ebuild is skipped with a warning (D6).

### D3. One function finds the place for a new line

It returns the end of the last complete `inherit` command outside of functions and `if` blocks, following wrapped lines. The word has to be exactly `inherit`. Without one, `KEYWORDS` and `SLOT` still go to the end of the file, and a dependency is still refused.

### D4. Dependencies are read and changed as atoms

A small tokenizer splits dependency values into atoms and everything else, and keeps the text between them, so that printing an unchanged value gives the same bytes. It runs over the `DEPEND` family and over variables of the same ebuild that those refer to.

- The rewrite replaces atoms whose package is exactly the runtime package. It keeps USE flags beyond the required ones, in their order. A blocker or a version pattern on that package is an error.
- When there is no such atom, a line `BDEPEND+=" <atom>"` goes after the last top-level `BDEPEND` assignment. When there is none, `BDEPEND="<atom>"` goes to the place of D3, in the form that is written today. When `BDEPEND` is assigned only inside `if` blocks, the rewrite is refused.
- `goBdependMatches`, `nodejsBdependMatches`, `sbclBdependMatches`, `ebuildHasDevLangGoBdepend` and the Bun check use the same atoms. Otherwise a kept USE flag would make every run find work again, and an atom in a message would hide a missing dependency.
- `Update.AtomClosure` takes its assignments from D1, which also makes reading linear, and expands variables in file order. References that the file does not assign are ignored, as before.

A consequence for autolith: its messages that name `>=dev-lisp/sbcl-2.6.10:=[source]` were raised together with the dependency, by accident. From now on they keep the version they have. The follow-up in the overlay removes the version from those messages.

### D5. A slot has a stable and a testing version for each arch

`PythonSlot` keeps, for each arch, the newest version with a bare keyword and the newest with any keyword. `parsePyVer` and `clauseOk` compare whole release numbers by the rules of PEP 440: missing components are zero, `~=` and `.*` compare prefixes. `_pN` and `-rN` are dropped before comparing, because PEP 440 has no such parts.

Lane functions ask for the version of their arch and tier. `slotsInProbeOrder`, `chooseSlot` and `pdmRecordedSync` have no arch, so a slot counts as bare when the newest version that is stable on any arch fits, and as tilde-only when only the newest version with any keyword does.

The Pdm packer needs one version for the chosen slot. It gets it from the same inventory and the same rule, applied to the candidate's own specifier, right before packing. The plan keeps only the slot, so its stored form does not change.

Alternative: ask whether some patch release of the slot fits. That needs no version, but it is wrong for `<=3.13` and `==3.13`.

### D6. Pre-releases and unreadable Gentoo ebuilds leave the inventory

`pythonEbuildRows` drops `_alpha`, `_beta`, `_pre` and `_rc`. A Gentoo ebuild whose needed assignment cannot be read is dropped too, and discovery returns those next to the inventory. The report module that already warns about unreadable versions prints them, once for each file.

Alternatives: failing the package lets one odd Gentoo ebuild block every package on that runtime. The operator cannot fix that file. This follows the decision for unreadable upstream versions.

### D7. toml-parser replaces the scanner

`classifyPyprojectBuild` parses the document and looks up `build-system.requires`, like `projectName` in `Update.Pdm.Deps` does. The scanner and its string and comment helpers are deleted. A document that is not valid TOML becomes an error. PEP 517 frontends reject it as well, so the package could not be built anyway.

### D8. Versions keep their order, and large numbers stay text

`parseEbuildVersion` parses components as `Integer` and returns `Raw` when one does not fit into a `Word`. The order is unchanged. In a scratch copy with Portage's order, only the unit test that states the rule failed, out of 2,022 tests. By reading, the real dependents are the tag functions, because dolt tagged one release as `v1` and `v1.0.0`. Go, Rust and Node floors have their own comparison, which also pads with zeros.

Leading zeros: 2 of 8,231 tags of 37 upstreams have them (`dolt v040.15` and `badger v20.07.0`), and the check for full releases already skips both.

### D9. Four small readers

- The `cfg` parser accepts a comma at the end of a list, and the atoms `true` and `false`. Cargo accepts all three.
- `parsePdmDryRun` removes terminal escape sequences before it removes markup. Only known markup tags are removed, so extras such as `uvicorn[standard]` stay intact.
- `parseFreeze` accepts a name and a version that have only the characters of one, and quotes the line otherwise.
- `parseEnginesMinimum` accepts at most three numbers. The stored npm table showed this one (fault 17), after the design was written.

### D10. The seed and the number of cases are defaults in `test/Main.hs`

Two more `adjustOption` calls work like the one for the timeout. One turns tasty's "no seed" into a fixed seed, and the other turns its default of 100 cases into 1,000. Everything given explicitly wins, except an explicit 100, which looks the same as the default.

`just properties [cases]` runs the pattern `/Properties/` on the dev flavor. It draws a seed from the system, prints it, and passes it with the number of cases (100,000 unless given) and a longer timeout. The recipe has to choose the seed itself, because tasty has no option for "random" once a default is set.

Alternatives: a random seed in the gate finds more over time, but then a documentation commit can fail because of an old parser fault, and the counts move by up to 15 expressions and 4 alternatives.

### D11. References are tables, made by one script

`test/fixtures/references/` holds one tab-separated file for each reference, a README with tool versions and commands, and `generate.py`, which writes the tables. Only a contributor who refreshes them runs the script.

| Table | Reference | Contents |
|-------|-----------|----------|
| `requires-python.tsv` | `packaging` | Every operator with 1 to 3 components and with `.*`, against the versions on both sides of the boundary |
| `versions.tsv` | Portage `vercmp` | Pairs with different lengths, zeros and revisions |
| `pyproject.tsv` | `tomllib` | Every form of the build-system table |
| `assignments.tsv` | bash | Every quoting form, with the value that bash assigns |
| `atoms.tsv` | Portage | Dependency strings with their packages, and whether an atom matches a version |
| `cfg.tsv` | rustc | Conditions with their value on each family |
| `engines.tsv` | npm `semver` | Ranges with their lowest version |

Each table stays below a few hundred rows, chosen by shape and not at random. Rows where the program differs on purpose are named in the test: trailing and leading zeros, ignored revisions, refused engine ranges, and refused slots.

### D12. Properties sit in a group "Properties" in each test module

That keeps them next to the examples and gives the recipe its pattern. The existing six move into such groups.

| Law | Function | Found in scratch | Found later |
|-----|----------|------------------|-------------|
| Reading gives the value that was written, in every form | Assignment reader | Faults 1, 10 | Nothing |
| The other lines and the comment stay the same | Each setter | Faults 1, 5 | Nothing |
| Reading back returns what was set | Each setter | Fault 10 | Nothing |
| Setting the current value changes nothing | Each setter | Nothing | Nothing |
| A second run changes nothing | Each setter and rewrite | Nothing | Nothing |
| Atoms of other packages, comments and messages stay the same | Runtime rewrites | Faults 2, 4 | A fault in the new code |
| The final value has the new atom and all old ones | Runtime rewrites | Fault 3 | Nothing |
| Every overlay package in the text is found, or the text is refused | Dependency reader | Fault 8 | The same fault |
| Printing an unchanged value gives the same text | Dependency tokenizer | New code | Nothing |
| Clauses joined by commas hold when each one holds | `requires-python` | Not run | Nothing |
| `!=` is the opposite of `==`, and `~=X.Y` equals `>=X.Y,==X.*` | `requires-python` | Fault 6, by reference | Nothing |
| The order is total, and rendering a parsed version keeps its value | Versions | Fault 12 | Nothing. The generator was too weak at first |
| A document with a build-system table never gives the fallback | Build requirements | Fault 7 | Nothing |
| Conditions follow the rules of `not`, `any` and `all` | Cargo conditions | Fault 11 | Nothing |
| Each line gives one entry or an error | uv freeze | Fault 14, by hand | Nothing |
| The result is the same with and without styling | pdm dry run | Fault 13 | Nothing |
| Exactly the named records are removed | Manifest | Nothing | Nothing |
| Normalizing a name twice changes nothing, and separators do not matter | Names | Nothing | Nothing |

The last column says what the law found while this change was written. The fault was in the first version of the tokenizer: it started the version of `>=dev-lang/go-${MIN}` at the hyphen of `dev-lang`, so that atom was skipped. Two cases and three shrinks were enough to show it. The generator for versions was too weak until the function was broken on purpose (D13).

A generator for ebuilds varies the quoting, comments, blank lines, indentation, the final newline, and the lines before and after. It builds a value of a record type, so that shrinking removes whole lines and moves to simpler forms. Laws about forms use `checkCoverage`, which costs nothing extra while the forms are common. Sizes are bounded, because the first draft produced values of 10,000 characters and spent its time on fault 15.

### D13. Each function is broken once on purpose

For every row of D12, one temporary edit shows that the property fails: for example treat a single quote as text, drop the last line, compare only two components, return the fallback for a header with spaces, or skip a line of the freeze output. The names of the failing properties are recorded in tasks.md, and every edit is reverted.

### D14. Old cached plans are not used

A stored plan for a Uv, Pdm or Cargo package could rest on the old rules. The version of the check cache document goes from 1 to 2, so the first run after the update checks everything again. The Cargo policy key alone would not cover Uv and Pdm.

## Risks / Trade-offs

- [The new reader changes how every `DepsAndAssets` ebuild is written] → Before the change, a script stores what the old code writes for all 62 overlay ebuilds with unchanged values, and with a raised runtime version. Afterwards the first set must be identical, and the second may differ only in the autolith messages.
- [The reader refuses an ebuild that worked before] → It is run over all 62 overlay ebuilds and the runtime ebuilds of the Gentoo tree. None may be refused.
- [Fixed inputs find nothing new] → The long run is one command, and CONTRIBUTING.md says when to use it. Every fault it finds becomes an example test.
- [A changed generator changes the inputs and moves the coverage] → The measured spread is at most 15 expressions and 4 alternatives, and the raise margin is larger.
- [The stored answers grow old] → They describe fixed rules (PEP 440, TOML, shell quoting). The README has the versions and the command.
- [Portage and the program disagree about `>x-2.4` and `2.4.0`] → Accepted and documented. No current overlay dependency has such a pair.
- [The change is large] → The groups in tasks.md are independent enough to be reviewed one by one, and each ends with a green test run.

## Migration Plan

No data has to be converted. The first `outdated` or `update` after the change ignores the old check cache. To roll back, revert the commit. The older program then ignores the newer cache document in the same way.
