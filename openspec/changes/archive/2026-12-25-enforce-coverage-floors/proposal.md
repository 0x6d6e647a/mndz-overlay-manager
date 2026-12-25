# Proposal

## Why

The quality gate measures test coverage but never fails on it, so coverage can slip unnoticed. The measurements that were missing when floors were first put off now exist: the numbers are stable from run to run, and coverage rose from 79.5% to 83.2% of expressions over the last 26 code commits.

## What Changes

- **Overall floors.** `just check` and pre-commit fail when Overall coverage drops below 83.0% of expressions or 71.0% of alternatives. Booleans stay report-only.
- **Floors stay current.** The gate also fails when Overall is more than 1.0 point above a floor, and prints the new value to set. Floors are raised by hand.
- **Per-module floor.** Every scored module needs 60% of its expressions covered. Eight modules are listed as exceptions, each with a reason. An exception must be removed once its module reaches 65%.
- **No silent gaps.** The gate fails when a library module is neither scored nor listed as unscored. The module that Cabal generates for data paths is no longer scored.
- **One committed file.** Floors, exceptions, excluded modules and unscored modules live in `.config/coverage.floors`, in the field syntax of `.cabal` files.
- **Two test runs instead of three.** Overall is computed by merging a Unit run with a run of every other test. Each test runs once, and the coverage step gets about 18 s shorter.
- **Useful failures.** A failure lists every broken rule with the measured value, the floor, how much is missing and where the HTML report is. It also shows which modules changed most since the last local pass.
- **No Python in the gate.** A Haskell script, run by the `runghc` that ships with GHC, replaces the Python code in `scripts/coverage`. The test suite tests it.
- **`just coverage-release` only reports.** Floors apply to the debug coverage build.
- **Rules for changing floors.** `CONTRIBUTING.md` and `AGENTS.md` say that lowering a floor, or adding an exception or an unmeasured module, needs an explicit decision by the user.

## Non-goals

- New tests for `Update.Pdm.Deps`, `Update.Uv.Deps`, `Update.Deps.Plan` or `Update.Apply.Materialize`.
- New property tests, or a separate report row for them.
- Scoring `app/Main.hs`.
- Counting code that runs only in child processes of the test suite.
- Coverage of changed lines, mutation testing, or any coverage engine other than GHC's `hpc`.
- Any change to the CLI, the configuration, or what the work commands do.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `test-coverage`: the coverage entrypoint enforces floors, requires every library module to be scored or listed, computes Overall from two runs, and explains a failure.
- `git-hooks-quality-gates`: the coverage step of the pipeline also fails on the coverage checks.
- `dev-task-runner`: `just coverage` checks the floors, while a pattern run and `just coverage-release` do not.
- `project-docs`: `CONTRIBUTING.md` documents the floors and how to change them, and `AGENTS.md` forbids loosening them without an explicit user decision.

## Impact

- **Gate**: `scripts/coverage`, a new `scripts/CoverageGate.hs`, a new `.config/coverage.floors`, and comments in `.config/hk.pkl` and `justfile`.
- **Tests**: a new `test/Test/CoverageGate.hs`. The test suite in `mndz-overlay-manager.cabal` also compiles the script and gains the dependencies `hpc` and `Cabal-syntax`, which ship with GHC.
- **Docs**: `CONTRIBUTING.md` and `AGENTS.md`.
- **Reports**: `coverage/summary.json` loses `phase` and gains the floors and the flavor. The text reports under `coverage/xml/` go away.
- **Product code**: none.
- **Order**: the next change, which adds tests for the weakest modules, will remove exceptions and raise the floors.
