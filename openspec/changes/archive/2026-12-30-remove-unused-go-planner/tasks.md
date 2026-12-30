# Tasks

## 1. Before the work

- [x] 1.1 Confirm that no other session and no `update` is building in `dist/`. Verify that `git status --short` shows nothing but this change's folder, and that `git diff 957d533 -- src app test` is empty. If something has changed, check the design against it first.
- [x] 1.2 Build the release binary of the unchanged code and keep a copy of it outside `dist/` for 5.2. Verify that the copy runs `list`.

## 2. Tests on the real planner (D4, D5, D6)

- [x] 2.1 Add `offlineDepsPlanOps` to `test/Test/Support.hs` and let `mkTestApplyEnv` start from it instead of `productionDepsPlanOps`. Verify that the whole test suite passes unchanged. A test that fails now used the network, so fake what it needs.
- [x] 2.2 Add the ceilings test, the early stop test and the progress test to `test/Test/Lanes.hs`, on `planDepsPackageWithProgress`. Verify that they pass. Then verify, one at a time and each undone afterwards, that the ceilings test fails when discovery counts `go-9999`, that the early stop test fails when `buildCandidates` never stops early, and that the progress test fails when `planWith` reports the listing before the ceilings.
- [x] 2.3 Let `runWalkNeeds` in `test/Test/UpstreamTag.hs` open its store inside its own temporary directory. Verify that the walk tests pass and that they leave no `om-store-` directory behind.
- [x] 2.4 Add the property for the shared, Uv and Pdm walks. Verify that it passes, that each row takes less than 10 seconds, and that `just properties` passes for it. Then verify, each undone afterwards, that the shared row fails when `buildCandidates` stops at the first filled lane, and that the Uv and Pdm rows fail when `planPythonTags` does. If a row fails on the unchanged code, stop and ask.

## 3. Remove the old Go planner (D1, D4, D6)

- [x] 3.1 Delete the seven old tests in `test/Test/Lanes.hs` with their helpers, the "Go walk" row, the "go.mod (Go planner)" row with its examples, and the `_goView` line. Verify that the remaining tests in those four modules pass.
- [x] 3.2 Let `mkTestApplyEnv` take a `DepsPlanOps -> DepsPlanOps`, and change its 27 calls as in D6. Verify that the test suite passes with no other change to a test's expectations, and that `git grep -nw PlanOps -- test` finds only comments.
- [x] 3.3 Remove the functions and the record of D1, `toGoPlanOps` and `aePlanOps`. Verify that the build has no warnings and that `grep -rnE 'planGoPackage|toGoPlanOps|aePlanOps|planFromTargetsWithAtom\b|\bpo[A-Z]' src app test` finds nothing.
- [x] 3.4 Correct the mentions of `PlanOps` in the documents and comments that D7 lists. Verify that `git grep -nw PlanOps -- . ':!openspec'` finds nothing.

## 4. Remove the work slots (D2, D3)

- [x] 4.1 Remove the work budget from `src/CLI/Jobs.hs` and `src/Update/Deps/Plan.hs`, the net jobs argument from the two production functions and their 15 callers, and `testWorkBudgetBound`. Verify that the build has no warnings, that the test suite passes, and that `git grep -niE 'workbudget|withWorkSlot|work.budget|work slot' -- src app test` finds nothing.
- [x] 4.2 Raise `schemaVersion` to 4 and correct the three lines in `test/Test/Metrics.hs`. Verify that the metrics tests pass and that no code in `src` asks for a slot of kind `work`. The run in 5.2 checks a real file.
- [x] 4.3 Update the three places in `README.md` that name the metrics format (D3). Verify them against the delta of `project-docs`.
- [x] 4.4 Remove the work budget from the Purpose of `openspec/specs/cli-concurrency/spec.md`. Verify with `grep -rniE 'work.budget|work slot|nested (Go|work)' openspec/specs` that only requirements in this change's deltas still mention it.

## 5. Quality gate

- [x] 5.1 Run `openspec validate remove-unused-go-planner --strict` and `just check`. Verify that both pass, without a lowered coverage floor and without a new exception for stan, weeder, coverage or compiler warnings.
- [x] 5.2 Run `outdated --refresh` with the binary of 1.2 and then with the new one, close together. Verify that the output is the same, that both runs use the same number of upstream files (`upstream_files.fetched` plus `upstream_files.reused`), and that the new run's `run.jsonl` has `schema` 4 and no wait of kind `work`.

## Workflow follow-up

- Archive the change and merge its five spec deltas. Check that no file in `openspec/specs` mentions a work budget or nested Go planning any more.
- Commit it before the change for the apply path that only tests use is created.
