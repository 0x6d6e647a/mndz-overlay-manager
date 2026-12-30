# Tasks

## 1. Before the work

- [x] 1.1 Confirm that no other session and no `update` is building in `dist/`. Verify that `git status --short` shows nothing but this change's folder, and that `git diff 4784e6d -- src app test` is empty. If something has changed, check the design against it first.

## 2. The "ahead of upstream" message (D4)

- [x] 2.1 Add the text to `src/Update/Check.hs`, use it in `notRenamed`, and give `planGitMv` the case for `Ahead`. Add a test to `test/Test/CheckPlan.hs` that calls `planPackage` for a package that is newer than upstream and for one that is equal to it. Verify that it expects the two texts of the spec and that it fails without the new case.
- [x] 2.2 Add a test to `test/Test/ArchitectureRuns.hs` with `dev-util/grok-bot-bin` at 1.16.0, amd64 at 1.17.0 and arm64 at 1.15.0. Verify that `outdated` and `update` each log both warnings, that nothing is committed, and that `testWaitingIsCurrent` still expects one warning.
- [x] 2.3 Add the sentence to the "Targets" paragraph of `update` in `README.md`. Verify its example against the first scenario of the `update-command` delta.

## 3. Tests on the real plan phase (D1, D3, D5)

The copy stays until all of this passes.

- [x] 3.1 Export `applyNeedsWork`, and add `planAndApplyWith` and `planAndApply` to `test/Test/Support.hs`. Verify that `testNpmFullPathSuccess` passes with the helper and that the build has no warnings.
- [x] 3.2 Change the 72 calls of `applyPackagePhase1`, one module at a time. A test that sets `aeFetcher` passes that fetcher to `planAndApplyWith`. Verify that all tests pass and that only `testOpencodeArm64Progress` has another expectation, as in D3. If any other expectation would have to change, or a kind of package does not work with the helper, stop and ask.
- [x] 3.3 Check that the moved tests see a wrong plan. Verify, one at a time and each undone afterwards, that some of them fail when `planGitMv` plans the local version, when `planDeps` leaves `pdContentFix` empty, and when `planChannelPackage` leaves out the last unit. Tests that called the planner before this change do not count.
- [x] 3.4 Move `testApplyOverlayJobs1SoftHardMix` and `testApplyOverlayJobsConcurrent` to `planPackages` and `applyOverlayFromPlan`. Verify that their checks are the same as before. Then verify, each undone afterwards, that the first fails without the git work tree check in `applyOverlayFromPlan`, and that the second fails when the overlay commit does not take `aeOverlayLock`.
- [x] 3.5 Split `trackedPlan` out of `planEach`, and replace `testApplyProgressSoftSkipHandle` with a test of the three outcomes. Verify that it passes, and that it fails when a skipped package is reported as a success.
- [x] 3.6 Move the `contentFixNeeded` test to `planPackage`. Verify that the version is planned as a content fix without a Manifest and without the vendor entry, and that the package is skipped with a complete Manifest.
- [x] 3.7 Let the three callers of `materializePlan` call `applyDepsAndAssetsFromPlan`. Verify that their checks are the same as before.

## 4. Remove the copy (D2)

- [x] 4.1 Remove the functions of D2 and their exports. Verify that the build has no warnings, that all tests pass, and that `grep -rnwE 'applyOverlay|applyPackagePhase1|applyPackagePhase1Tracked|applyGitMv|applyChannels|packageEbuilds|applyDepsAndAssets|depsApplyPlanProgress|listLocalNonLivePVs|contentFixFromAssessment|contentFixNeededEnv|contentFixNeeded|npmPlanDonor|materializePlan' src app test` finds nothing. This includes comments and test names.
- [x] 4.2 Remove the `planDone` argument from the three functions of D2, with the `0` of their callers. Verify that `testMaterializeStepBudget` still checks the upper bound for two versions, now 18, and that `grep -rnw planDone src test` finds nothing.
- [x] 4.3 Remove `aeFetcher` from `ApplyEnv`, `src/Update/Spine.hs` and the tests. Verify that the build has no warnings, that all tests pass, and that `grep -rnw aeFetcher src app test` finds nothing.
- [x] 4.4 Run weeder on the library and the program without the tests, with a temporary configuration outside the repository. Verify that it reports no function of `Update.Apply`, `Update.Apply.GitMv` or `Update.Apply.Materialize` that lost its last user through this change.

## 5. Quality gate

- [x] 5.1 Run `openspec validate run-apply-tests-on-real-planning --strict` and `just check`. Verify that both pass, without a lowered coverage floor and without a new exception for stan, weeder, coverage or compiler warnings. Compare the coverage with the numbers in the design.

## Workflow follow-up

- Archive the change and merge its two spec deltas. Check that `openspec/specs/cli-activity/spec.md` no longer mentions "Step telemetry for long package pipelines".
- Commit it before the change for ebuilds that cannot be read is created.
