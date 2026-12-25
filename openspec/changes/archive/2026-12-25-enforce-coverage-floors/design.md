# Design

## Context

See proposal.md for the motivation. Facts that shape the approach:

- `scripts/coverage` runs the suite three times (Overall, Unit, Integration), writes `hpc` reports, and builds `coverage/summary.json` with Python. It enforces nothing.
- It deletes `coverage/` at the start of every run.
- hk hides the standard output of a passing step on a terminal, and shows its standard error. A step that hk reuses from its cache prints nothing.
- hk keys the coverage step on `.config/**` and `scripts/**`, so an edited floor or script reruns it.
- `Overall`, `Unit` and `Integration` score the library only. `app/Main.hs` is not part of the test binary.

### Summary for later sessions

| Topic | Result |
|-------|--------|
| Final floors | Overall 83.0% of expressions and 71.0% of alternatives; 60% of expressions per module. Booleans have no floor |
| Slack below the lowest measured run | 164 expressions (0.17 points) and 54 alternatives (0.64 points) |
| Measured noise | 24 expressions (0.025 points) and 3 alternatives (0.035 points) over 41 full runs |
| Cause of the noise | Thread timing and lazy values that are only sometimes evaluated, in 9 modules |
| Per-module exceptions | Eight, listed in D4 |
| How Overall is computed | By merging a Unit run and a run of every other test (D6) |
| Property row | Not included (D11) |

### Evidence

All numbers are from b3a3b68, with the coverage-dev binary. "Scored" means the library without `Update.Apply.TestSupport` and `Paths_mndz_overlay_manager`.

**Noise.** 41 full runs, one at a time, all 1894 tests passing in each: 20 idle, 6 on 2 CPUs, 4 on 1 CPU, 8 under 8 busy loops, and 3 with a reduced environment. Then 10 Unit runs and 10 Integration runs, merged in all 100 pairs. Load did not widen the range.

| Metric | Scored total | 41 full runs | 100 merged pairs | If every unstable spot missed at once |
|--------|--------------|--------------|------------------|--------------------------------------|
| Expressions | 95734 | 79625–79649 | 79624–79639 | 79611 |
| Alternatives | 8480 | 6075–6078 | 6075–6077 | 6073 |

The noise comes from thread scheduling (a worker finds its result ready, or has to wait; a value comes from a cache, or is fetched) and from lazy values that only some schedules evaluate. The modules it touches, by size of the effect in expressions:

| Module | Range | Share of the module |
|--------|-------|---------------------|
| `CLI.Jobs` | 727–736 of 773 | 1.16% |
| `Update.Apply.GitMv` | 975–983 of 1333 | 0.60% |
| `Update.AtomClosure` | 2454–2459 of 2956 | 0.17% |
| `Update.Check` | 1431–1435 of 1730 | 0.23% |
| `CLI.Progress` | 2840–2844 of 3028 | 0.13% |
| `Update.OverlayWaves` | 354–357 of 383 | 0.78% |
| `Update.Apply` | 1700–1703 of 2077 | 0.14% |
| `Update.Spine` | 1524–1525 of 1924 | 0.05% |
| `Smoke.Run` | 488–489 of 539 | 0.19% |

The lowest of them is at 73% in its worst run, so noise cannot carry a module across the 60% floor. Every module between 24% and 68% had the same count in every run.

**Child processes.** The test binary starts itself again for the hangup, priority and GPG probes, and every child gets its own coverage file, which is deleted with its temporary directory. Their coverage is lost, and never overwrites the parent's. Keeping it would add 394 expressions (0.41 points) and 19 alternatives. `Process.Hangup` would go from 24% to 94%, and `Update.SshAgent` from 59% to 66%.

**Deletions.** Removing 500 covered expressions lowers Overall by 0.09 points, and 1000 lowers it by 0.18. The largest single module, `CLI.Progress`, would cost 0.35.

**History.** The last 26 commits that touch code (cbd3d57 to b3a3b68), rebuilt and measured: expressions rose from 79.55% to 83.20%, alternatives from 67.64% to 71.65%. The largest drops in one commit were 0.03 points of expressions and 0.10 of alternatives.

**Optimized build.** Three `coverage-release` runs gave 79636–79644 expressions and 6076–6077 alternatives, the same as the debug build within noise.

## Goals / Non-Goals

**Goals:**

- Coverage cannot slip by more than the slack without a failure that names the cause.
- The gate never fails at random.
- One place holds every number and every exception, and a wrong entry in it fails fast.
- The checker is tested by the suite that it checks.

**Non-Goals:**

- Raising coverage. The exceptions record where that work is.
- Rewriting `scripts/coverage` as a whole. It keeps running Cabal and `hpc`.
- Recovering the coverage of child processes.

## Decisions

### D1. Overall floors of 83.0% and 71.0%, with no floor for booleans

| Metric | Covered now | Needed for the floor | Below the lowest merged run | Below the worst case |
|--------|-------------|----------------------|-----------------------------|----------------------|
| Expressions | 79624–79639 | 79460 | 164 | 151 |
| Alternatives | 6075–6077 | 6021 | 54 | 52 |

The slack is many times the noise. It also bounds what can slip in: about 210 new expressions, or 77 new alternatives, without any test.

A check compares exact counts as fractions, so a value exactly at the floor passes. Displayed percentages are cut off after two decimals and never rounded up.

*Alternatives:* Floors of 83.1 and 71.5 also hold, but leave only 11 alternatives of room. A floor for booleans would be a third number to maintain for 2253 conditions, and the code behind their branches already counts as expressions.

### D2. A percentage, not a cap on missed expressions

A cap on the number of uncovered expressions reacts to every new module, even a well-tested one. It would have blocked 6 of the last 25 code commits, while Overall rose. A percentage floor can fail when well-covered code is deleted, but the slack absorbs about 1000 deleted expressions.

### D3. Floors are raised by hand, and the gate asks for it

The gate fails when a metric is more than 1.0 point above its floor. Exactly 1.0 passes. The message gives a new value for every floor that can be raised, so that one edit settles both.

The suggested value is the measured value minus 0.1 points, rounded down to a half point. That leaves between 0.1 and 0.6 points of slack, always more than the worst case of the noise (0.04 points of expressions, 0.06 of alternatives), and always raises the floor by more than 0.4.

Replayed over the 25 commits, this rule asks for three raises (f1dca2f, e20994f, fe0f123) and never leaves a floor above the next commit's coverage. A limit of 0.5 points would have asked for about seven.

Alternatives are at 71.65% with a floor of 71.0%, so 30 more covered alternatives trigger the first raise. The next change will probably do that.

*Alternatives:* A hint cannot work: the floors of 26 commits ago would now leave 3.8 points of room. Raising the file automatically would make the gate edit a tracked file during a commit.

### D4. A floor of 60% of expressions per module, with eight exceptions

| Module | Covered | Share | Needed for 60% | Reason in the file |
|--------|---------|-------|----------------|--------------------|
| `Update.Pdm.Deps` | 0 of 1104 | 0% | 663 | no tests yet |
| `Update.Uv.Deps` | 149 of 1393 | 10.69% | 836 | few tests |
| `Process.Hangup` | 25 of 103 | 24.27% | 62 | tested in child processes, whose coverage is lost |
| `Update.GitHubToken` | 129 of 299 | 43.14% | 180 | undertested |
| `Smoke.Ceilings` | 58 of 105 | 55.23% | 63 | undertested |
| `Update.Manifest.Dist` | 73 of 125 | 58.40% | 75 | undertested |
| `Update.SshAgent` | 689 of 1160 | 59.39% | 696 | partly tested in child processes, whose coverage is lost |
| `Update.Gate.Staging` | 58 of 97 | 59.79% | 59 | undertested |

The closest module that passes is `Update.Auth` with 177 of 282 (62.76%), 7 expressions above the floor. There is no special rule for small modules: every module under 50 expressions is above 72%.

Over the 26 commits, this floor would have stopped one new module, `Process.Hangup` in f405cb5.

### D5. An exception must go at 65%

An exception fails the gate once its module is 5 points or more above the per-module floor. Between 60% and 65%, both keeping and removing it pass, so a module near the floor cannot flip the gate back and forth. The 5 points are relative to the floor, so they move with it.

An entry that names a module the package does not have always fails, for exceptions, excluded modules and unscored modules alike.

### D6. Overall is the union of two runs

`scripts/coverage` runs the tests twice, one after the other:

| Run | Tasty pattern | Tests now |
|-----|---------------|-----------|
| `unit` | `$2 == "Unit"` | 1471 |
| `integration` | `$2 != "Unit"` | 423 |

The two patterns are complements, so a test outside both groups cannot be missed: it lands in the second run. `hpc sum --union` merges the two into `coverage/tix/overall.tix`, and the HTML report uses that file. An expression counts as covered when either run reached it.

The merged result matches a full run within noise, and the same floors fit both. The step drops one of three test runs, about 18 s of 54 s. Each test runs once instead of twice, which also halves the chance that a flaky test fails the gate.

The patterns go through `--test-option`, one argument each. Cabal expands `$name` variables in that option, and passes `$2` through unchanged.

`just test` still runs both groups in one process.

*Alternatives:* Keeping the full run costs 18 s for a number that the union already gives. Comparing test lists to find stray tests needs more code than the complement.

### D7. Every library module is scored or listed

The module list comes from the `exposed-modules` and `other-modules` fields of the `library` section in `mndz-overlay-manager.cabal`. That has two advantages over listing files under `src/`: a new file that is not in the package yet does not fail the gate, and `.hsc` modules need no special case. The compiler already fails the release build on a module that is missing from the package file.

The checker reads those fields with the same field parser as the floor file. The full package parser that ships with GHC 9.10.3 does not accept this file, because `cabal-version: 3.14` is newer than it knows.

Three modules have no coverage data now, and all three are listed:

| Module | Reason in the file |
|--------|--------------------|
| `Build.GitRev` | runs only while compiling |
| `Smoke.Prefix.Embed` | runs only while compiling |
| `Update.Materialize` | only re-exports, so it has nothing to score |

`Paths_mndz_overlay_manager` moves to the excluded modules, next to `Update.Apply.TestSupport`. `TEST_EXCLUDES` goes away: the totals are identical without it, because the `--include` filter already selects the library.

### D8. The floor file

`.config/coverage.floors` uses the field syntax of `.cabal` files:

```
-- Coverage floors for `just check`. See CONTRIBUTING.md, "Coverage floors".
-- Raise them by hand when the gate asks. Lowering a floor or adding an
-- entry below needs an explicit decision.

expressions:        83.0
alternatives:       71.0
module-expressions: 60.0

-- Below the per-module floor.
exception Update.Pdm.Deps
  reason: no tests yet

-- Not product code.
excluded Update.Apply.TestSupport
  reason: test scaffolding

-- No coverage data.
unscored Build.GitRev
  reason: runs only while compiling
```

The remaining entries follow D4 and D7. The parser reports the position of every entry. It lets some mistakes through, so the checker rejects them:

| Mistake | What the parser makes of it | Checker |
|---------|-----------------------------|---------|
| `expressions 83.0` without the colon | a section named `expressions` | unknown entry |
| the same field or module twice | two entries | repeated entry |
| `expressions: 83.0 -- note` | the value `83.0 -- note` | not a number |
| `expressions: 830` | the value `830` | not between 0 and 100 |
| an entry without `reason` | an empty section | missing reason |

The 1.0 point limit, the 5 points of D5 and the suggestion rule are constants in the checker. They are rules rather than measurements, and relaxing one counts as loosening.

*Alternatives:* TOML would match `stan.toml` and `weeder.toml`, but GHC ships no TOML parser, so the script could not run on its own. A plain text format needs a parser of our own. Constants in the script would mix policy and code.

### D9. A Haskell script that the test suite also compiles

`scripts/CoverageGate.hs` is an executable script. Its first lines are:

```haskell
#!/usr/bin/env -S runghc --ghc-arg=-package-env=-
{-# LANGUAGE GHC2024 #-}

module CoverageGate (main, ...) where
```

It uses only packages that ship with GHC: `hpc` reads the coverage data, and `Cabal-syntax` parses the two files. `-package-env=-` keeps a package environment in the home directory from hiding them. A prototype gave the same totals as `hpc report` in about 2 s.

| Command | When | What it does |
|---------|------|--------------|
| `hpc-filters` | Before the tests | Validates the floor file against the package file, then prints the `--include` and `--exclude` arguments for `hpc` |
| `check` | After the reports | Prints the table, writes `coverage/summary.json`, and runs the checks when the flavor is `coverage-dev` |

`scripts/coverage` then does this, in order:

1. `hpc-filters`, so that a broken floor file fails in under a second.
2. The two test runs.
3. `hpc sum --union`.
4. `hpc report --xml-output` for each row, with `--per-module` for Overall, and `hpc markup`.
5. `check`. By now every report exists.

The two Python programs in the script go away, and so do the text reports they parsed. `coverage/summary.json` drops `phase`, keeps `engine`, `excludes`, `metrics` and `floors_enforced`, and gains `flavor` and `floors`. Nothing else in the repository reads it.

**Tests.** The test suite adds `scripts` to its source directories, lists `CoverageGate` as a module, and depends on `hpc` and `Cabal-syntax ^>=3.12`. A trial build plan picks the copies that ship with GHC. `test/Test/CoverageGate.hs`, in the Unit group, writes small coverage files into a temporary directory and runs the commands on them. A `--root` option points the script at that directory, because a test cannot change the working directory of the whole suite.

As a module of the test suite, the script is also covered by the release build's `-Werror`, by ormolu, hlint and weeder. One test calls `main` itself with a usage error, so weeder needs no new root.

*Alternatives:* A `cabal run` script could read TOML and is faster once built, but resolves its packages outside `cabal.project`, and may need the network on a new machine. A separate executable in the package would be installed with the product.

### D10. What a failure prints

All of it goes to standard error, and one run reports every failure. An example with invented numbers:

```
error: 2 coverage checks failed (floors: .config/coverage.floors)

  Overall expressions  82.71% (79182 of 95734), floor 83.0%: 278 more needed
  Update.Auth          58.86% (166 of 282), module floor 60.0%: 4 more needed

Largest changes since the last local pass (2026-12-25 09:12):
  Update.Apply.Materialize  expressions 2868 of 3994 -> 2426 of 3994
  Update.Auth               expressions 177 of 282 -> 166 of 282

HTML report: coverage/html/hpc_index.html
```

When a floor has to go up:

```
error: 1 coverage check failed (floors: .config/coverage.floors)

  Overall alternatives  72.04% (6109 of 8480) is more than 1.0 point above its floor of 71.0%.
  Set in .config/coverage.floors:
    alternatives: 71.5
```

The list of changes and the path of the HTML report follow every failed check. This example leaves them out.

After every passing check, the script stores the per-module counts in `coverage/last-pass`. `scripts/coverage` now deletes only the outputs it is about to rebuild, so that file survives. `just clean all` removes it.

The list shows up to ten modules, sorted by their effect on the failing metric: the change in covered expressions, minus the floor times the change in total expressions. This ranks both new untested code and deleted tested code. If only modules or entries failed, it uses expressions. Without a stored pass, it says so.

### D11. Not included

- **Property row.** The six property tests already count in Unit and Overall. Alone they reach 233 expressions (0.24%). A row would mean selecting them by name, which misses one in `Test.CaddyAnalyzer` and adds eight plain tests, or a custom filter in `test/Main.hs`. It can come with more property tests.
- **Floors for `coverage-release`.** The numbers match today, but it is not part of the gate. It reports, and says that floors apply to `coverage-dev`.

## Risks / Trade-offs

- [A new test with a timing-dependent path widens the noise] → The slack is about 50 alternatives and 160 expressions, against a noise of 3 and 24. A raise suggestion always leaves at least 0.1 points.
- [Two changes both raise a floor and conflict] → The conflict is one line. Keep the higher value and rerun `just coverage`.
- [Two changes each pass, and together end up more than 1.0 point above a floor] → The next gate run asks for one more raise. It is a one-line edit.
- [Deleting much well-tested code fails the floor without any new gap] → The list of changes shows the deletion. Lowering the floor is then a user decision.
- [A bug in the checker passes everything] → Tests cover each rule in both directions, and the tasks break each rule once on the real gate.
- [The hash of a module's coverage data does not match, for example after a partial rebuild] → `hpc` and the checker fail instead of scoring the module as empty.
- [`Cabal-syntax` changes with a new GHC] → The bound on `base` already makes a compiler upgrade deliberate, and the script is compiled with the tests.
- [A new module that only re-exports others fails as unscored] → The message names the entry to add. It needs the user's decision like any other entry.

## Migration Plan

1. Measure again at the commit where the work starts. The floors hold if Overall is at least 83.1% and 71.1%. Otherwise, stop and ask the user, since lowering a floor is the user's decision.
2. Add the script, its tests and the floor file, then switch `scripts/coverage` over.
3. Remove the old wording from the documentation and the living specs.

Two places in `openspec/specs/test-coverage/spec.md` cannot change through this change's spec delta, so a task edits them directly: the Purpose line, and the last paragraph of "Suite exercises required product surfaces" with its scenario "Floors remain unenforced after suite expansion". OpenSpec does not let a modified requirement drop a scenario, and that requirement is too long to be added again under another name.

To roll back, revert the commit. Nothing outside the repository changes.
