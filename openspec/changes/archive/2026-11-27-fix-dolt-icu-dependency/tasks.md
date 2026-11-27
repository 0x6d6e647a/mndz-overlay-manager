# Tasks

## 1. Verify and publish the Dolt revision

- [x] 1.1 Recheck the configured overlay and confirm 2.7.3 is still the current Dolt ebuild. Rename it to `dolt-2.7.3-r1.ebuild` and add `RDEPEND="dev-libs/icu:="` and `DEPEND="${RDEPEND}"` after `BDEPEND`. Review the diff for the rename and two assignments.
- [x] 1.2 Configure a test Dolt identity in the Gastown smoke container, then run `just run smoke dolt gastown` from the manager. Require `pass` in each eligible lane, including the Dolt version check and the Gastown town setup and status checks.
- [x] 1.3 With an index clear of unrelated changes, run `just run gencache dev-db/dolt` and review its signed cache commit. Verify both dependency fields resolve to `dev-libs/icu:=`, the old cache entry is gone, and the thin Manifest diff is empty.
- [x] 1.4 Create the signed Dolt revision commit and push it with the cache commit. Verify the overlay worktree is clean and the branch matches its upstream before starting the update.

## 2. Verify forward propagation

- [x] 2.1 Run `just run update dolt`. Confirm Dolt 2.7.7 or later passed its gate, was applied, and was pushed. Verify the generated ebuild and md5-cache still declare ICU for build and runtime. Confirm 2.7.3 was pruned if outside the runtime lane and dependency keep set.
- [x] 2.2 Run `openspec validate fix-dolt-icu-dependency --strict` and `just check` in the manager. Verify both succeed and review the planning diff for scope.

## Workflow follow-up

- Archive the change after verification. The living specs already cover this repair.
