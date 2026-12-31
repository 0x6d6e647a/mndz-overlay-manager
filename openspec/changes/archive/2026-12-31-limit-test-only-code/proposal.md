# Proposal

## Why

Weeder counts the test program as a user, so it says nothing about library code that only tests reach. An old Go planner (144 lines) and an old apply path (280 lines) stayed unnoticed that way for months, while their tests looked like cover for the real program. Both are gone now, so a check can keep new ones out.

## What Changes

- **A new blocking step, `test-only-code`.** `just check` and pre-commit fail when a group of library definitions that only tests reach has more than 20 lines. A group is definitions that refer to each other, and a single definition is a group of one. The step runs after weeder and adds about 4 s.
- **A failure that says what to do.** It lists the definitions of each group with file, line and length, and the test files that use them. It tells the reader to test the real code and delete this, to delete it with its tests, or to move it to `test/`.
- **No exceptions.** There is no list of allowed names. Raising the limit needs an explicit decision by the user.
- **`just weeder` runs both checks**, because both need the same fresh release build.
- **One group is over the limit today** and is deleted: `inspectMaterializeImage`, `missingImageMessage` and the one test that uses them, 22 lines. The program checks an override image with other code, which has its own test.
- **Two record fields that nothing reads are removed**: `ssName` and `peNetJobs`.

## Non-goals

- A check for record fields that nothing reads. 69 of its 71 reports would be false or doubtful.
- Reports on data types, class instances, or test-only code below the limit.
- A check on how much of the test code itself is used. Weeder already does that.
- Changes to the weeder step or its roots.
- Any change to the CLI, the configuration, or what the work commands do.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `git-hooks-quality-gates`: the pipeline gains a seventh blocking step that limits library code only tests reach. The rules on reused results and clean trees cover it too.
- `dev-task-runner`: `just weeder` runs the new check after weeder.
- `project-docs`: `CONTRIBUTING.md` documents the limit and what a failure asks for, and `AGENTS.md` forbids getting around it.

## Impact

- **Gate**: a new `scripts/TestOnlyCode.hs`, a new step in `.config/hk.pkl`, and the `weeder` recipe in `justfile`.
- **Tests**: a new `test/Test/TestOnlyCode.hs` and a fixture with the recorded definitions of 957d533. The test suite in `mndz-overlay-manager.cabal` also compiles the script and gains the dependency `ghc`, which ships with GHC. A dry run shows no other change to the build plan.
- **Product code**: deletions in `src/Update/Process/Docker.hs`, `src/Smoke/Container.hs` and `src/Update/Apply/Plan.hs`. No behavior changes.
- **Docs**: `CONTRIBUTING.md` and `AGENTS.md`.
- **Order**: this follows `remove-unused-go-planner` and `run-apply-tests-on-real-planning`, both archived. The rename of `Update.Go.Plan` and `Update.Go.Lanes` comes after it.
