# Design

## Context

See proposal.md for the motivation. Facts that shape the approach:

- `.config/weeder.toml` has `^Main\.main$` as root. It matches the `main` of the executable and of the test program, so weeder with all three HIE directories reports nothing that tests use.
- Weeder with only `dist/release/hie/lib` and `dist/release/hie/exe` reports exactly the library code that the program never reaches. It exits with 228 and prints `<package>: <file>:<line>:<column>: <name>`, without a length.
- Weeder takes that position from the span of the definition's node in the HIE file, and prints only the start.
- `scripts/CoverageGate.hs` is the model: a Haskell script run by `runghc`, which the test suite also compiles as a module.
- hk hides the standard output of a passing step on a terminal, and shows its standard error.

### Evidence

Measured on 2026-12-31. HEAD is 85bc827. The other states were built from `git archive` copies.

| State | Names only tests reach | Functions over 20 lines | Groups over 20 lines | Next largest group |
|-------|------------------------|-------------------------|----------------------|--------------------|
| 2026-11-19 (3842253) | 112 | 7 | 249, 138, 37, 26, 22 | 16 |
| 2026-12-08 (3e8ac66) | 120 | 7 | 250, 140, 37, 26, 22 | 16 |
| 2026-12-20 (3804af0) | 128 | 7 | 250, 140, 37, 26, 22 | 16 |
| 957d533 | 116 | 7 | 280, 144, 26, 22 | 16 |
| HEAD | 95 | 0 | 22 | 16 |

- The two largest groups are the old apply path and the old Go planner.
- The 37-line group is a Windows filter for uv: 7 functions, the longest 8 lines. The 26-line group belongs to the old apply path: 3 functions, the longest 16. Both are deleted by now.
- At HEAD the 95 names add up to 222 lines in 86 groups. The longest definition has 14 lines. Every group has at least one test file that uses it.

**Ways to measure length**, over the 3312 function and pattern bindings of the library and the executable:

| Way | Result |
|-----|--------|
| Spans in the HIE files | Every reported position in all five states had a definition (571 of 571) |
| Spans in the coverage `.mix` files | Equal to HIE for 3268 of 3269 library definitions. The other one is a CPP branch of another flavor |
| From the start to the next line that begins in column 1 | Too short for 127 definitions, by up to 49 lines, because every further equation begins in column 1 |

**Cost:** weeder 1.1 s, reading the library and executable HIE files with `runghc` 2.7 s, and the test files another 4.7 s.

## Goals / Non-Goals

**Goals:**

- Both old paths would have failed the gate, and so would the same code split into small functions.
- The message leads to a change in the tests or a deletion, not to a workaround.
- Nothing that weeder reports is skipped without an error.

**Non-Goals:**

- Computing reachability again. Weeder does that.
- Finding every kind of unused code. The gaps are listed under Risks.

## Decisions

### D1. Length comes from the HIE files

The script reads the HIE files that weeder just read, with the `ghc` library. A definition is a module-level `FunBind`, `PatBind` or `ClassDecl` node. Its key is the file name in the HIE header, the start line and the start column, which is what weeder prints. The message names the file of the node's span instead, because the header of a `.hsc` module names a generated file under `dist/`. Its length is `end line - start line + 1`.

This covers `where` clauses, several equations, operators, definitions from a Template Haskell splice and `.hsc` modules. A pattern binding such as `(a, b) = …` is one definition with two names, so it counts once even when weeder reports both. Instances never appear in the report, because `type-class-roots` is on, and neither do data types, because `unused-types` is off. A class without an instance in the program does appear. The library has no class at HEAD, but the check would otherwise stop on the first one with a wrong error. Weeder does not report pattern synonyms.

*Alternatives:* The `.mix` files have the same spans and need only `hpc`, but they hold no references (D2) and would tie the check to the coverage build. The column 1 rule needs no package, but it is wrong for exactly the long functions with several equations.

### D2. One limit of 20 lines, for connected groups

The graph has the reported definitions as nodes. Two of them are connected when one uses a name of the other, in either direction. Every connected component is a group, and a group fails when its lengths add up to more than 20.

A limit per function is not needed as well, because a single definition is a group of one. It would also miss the 37 and 26 line groups in the table above, and any path split into small functions. In all five states there was no group between 16 and 22 lines, and no group above 20 that the program needed.

The limit is a constant in the script, like the rules in `scripts/CoverageGate.hs`. There is no configuration file, because there is nothing else to configure.

*Alternatives:* 40 lines per group passes today without a deletion, but misses three of the five dead groups. Counting only what a function calls, instead of both directions, reports the same path several times.

### D3. A step of its own that runs weeder itself

`test-only-code` comes after `weeder` in `.config/hk.pkl`, with `check = "scripts/TestOnlyCode.hs"`, `cache = true`, `cache_inputs = workspaceCacheInputs` and `exclusive = true`. These inputs already hold everything the result depends on: the sources, `scripts/`, `.config/` and the package file.

The script runs `.tools/bin/weeder` with the repository's configuration on the two directories. It follows weeder's exit status:

| Exit status | Meaning for the check |
|-------------|-----------------------|
| 0 | Only tests reach nothing: pass |
| 228 | Read the report |
| Anything else | Fail, with weeder's own output |

A separate step gives a failure its own name, because unused code and test-only code need different fixes.

Blank lines in the report are ignored. A line that does not parse, or a position without a definition, ends the check with an error. So does a missing `.tools/bin/weeder`, with a pointer to `scripts/install-dev-tools`. HIE files from another GHC version fail in weeder first, before the script reads one.

*Alternative:* a second command in the weeder step mixes the two failures.

### D4. The message

A pass prints one line to standard output: the number of definitions and groups, and the size of the largest group next to the limit. A failure goes to standard error:

```
error: tests reach this library code, but the program never does (limit: 20 lines)

  22 lines in 2 definitions, used by test/Test/Ensure.hs:
    src/Update/Process/Docker.hs:770  inspectMaterializeImage  14
    src/Update/Process/Docker.hs:786  missingImageMessage       8

These tests say nothing about what the program does.
  - If the program does the same job elsewhere, test that code and delete this.
  - If nothing needs it, delete it together with its tests.
  - If it only helps tests, move it to test/.
See "Code that only tests reach" in CONTRIBUTING.md.
```

Groups come longest first, and so do the definitions in a group. The files after "used by" are the ones in `dist/release/hie/test` that use a name of the group. The script reads them only after a failure, so a pass does not pay for them.

### D5. The script is a module of the test suite

`scripts/TestOnlyCode.hs` starts with

```
#!/usr/bin/env -S runghc --ghc-arg=-package-env=- --ghc-arg=-package --ghc-arg=ghc
```

and exports `main`, a `gate` function that takes the two output handles and the arguments, the definition type, the function that reads the reported definitions and the one that forms groups. `--root DIR` selects the repository root, as in `CoverageGate`.

The test suite gains `ghc ^>=9.10`. It adds about 1 s of linking and 7 MB, and a dry run with it changed no other package version. `main` needs a test that calls it, or weeder reports it.

### D6. Three kinds of tests

1. **The rule, on plain data.** Groups of 20 and 21 lines, a chain of ten 15-line definitions, two unrelated definitions, two that share a third one, and a binding with two names.
2. **The old paths, on recorded data.** `test/fixtures/test-only-code/957d533.tsv` holds the 116 names of 957d533 with file, first line, last line and references. The test expects groups of 280, 144, 26 and 22 lines, and nothing else over 20.
3. **The whole command, on real HIE files.** A test writes a small module, compiles it with the `ghc` of the suite's own version (`ghc-9.10.3`, taken from `System.Info`), and puts a stand-in for weeder into the temporary root that prints a fixed report. The compiler runs with `-fno-code`, which still writes HIE files and takes 0.2 s. It covers several equations, `where`, an operator, a splice, a class, both exit statuses, weeder's own errors, an unreadable line and an unknown position.

Building 957d533 took 93 s, so it is done once while applying this change and not in the gate. The real weeder is not part of the test suite, but every gate run checks the lookup on all reported names.

### D7. Deletions

| What | Where | Why it is safe |
|------|-------|----------------|
| `inspectMaterializeImage`, `missingImageMessage` | `src/Update/Process/Docker.hs` | `overrideUnusableMessage` in `src/Update/Materialize/Ensure.hs` serves the override image. `testOverrideMissingNoBuild` covers it |
| `testInspectMissingMessage` | `test/Test/Ensure.hs` | It tests only the two functions above |
| `ssName` | `src/Smoke/Container.hs`, 2 test files | Set, never read |
| `peNetJobs` | `src/Update/Apply/Plan.hs`, 5 test files | Set, never read. The planner gets the job limit as an argument |

## Risks / Trade-offs

- **[What the check cannot see]** → Documented in `CONTRIBUTING.md`: code that a class instance reaches, because weeder treats every instance as used; data types; code whose result goes into a record field that nothing reads; and unrelated definitions, which each count alone.
- **[Two unrelated helpers share a third one that only tests reach]** → They count as one group. The message lists every definition, so the link is visible. No group in the five states came from this.
- **[A GHC upgrade changes the `ghc` library]** → The test with a compiled module fails, and the bound `^>=9.10` stops the build plan first.
- **[Code written ahead of its first use]** → A new module that only tests call fails the gate from 21 lines on. That is intended: connect it to the program in the same change.
- **[Stale HIE files of a deleted module]** → Weeder has the same problem and runs first. The remedy in `CONTRIBUTING.md` stays `just clean release && just build-release`.
- **[About 4 s more in the gate]** → Only when an input changed. An unchanged pass is reused.

## Migration Plan

The deletions and the step land in one commit, so the gate never fails on the known group. To roll back, remove the step from `.config/hk.pkl`; nothing else depends on it.
