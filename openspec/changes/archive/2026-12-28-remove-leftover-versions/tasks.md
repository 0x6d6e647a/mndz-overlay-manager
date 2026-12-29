# Tasks

The overlay is `../mndz-overlay`. Groups 1 to 3 change only the manager. Group 4 is the first real removal.

## 1. Rule and outdated

- [x] 1.1 Check the starting point. Verify that `openspec list` shows no other change with work in progress, that both worktrees are clean, and note which `dev-lang/bun-bin` versions the overlay has and which exact pins name it.
- [x] 1.2 Add the leftover rule of design D1 and print its lines in `outdated`. Replace the test "GitMv bun-bin does not use removal lines". Verify with tests for every scenario of "A version stays only if it is newest or needed" and "Outdated lists leftovers", and that a package with one version does not read the keep-set.

## 2. Update

- [x] 2.1 Print a line for each removed version, for all packages that are pruned (design D5). Verify with tests for every scenario of "Update prints each version it removed" that does not need the last step, `claude-code-bin` included, and that a package with a version line and a removal counts once in the run metrics.
- [x] 2.2 Find leftovers in the plan phase and pass them beside the plan results (design D2). Verify with tests that a leftover alone opens signing, SSH and the smoke session, that a run without work or leftovers opens none of them, and that `opencode` neither waits for `bun-bin` nor gets a different plan because of a leftover.
- [x] 2.3 Add the last step of design D3. Verify with whole-run tests in the style of `test/Test/Waves.hs` for every scenario of "Update removes leftovers as its last step", "Leftovers do not affect other packages" and "Removals that a run skips", including a run whose Bun commit waits for the build image, and a halted publish.
- [x] 2.4 Show the removal in the panel (design D6) and store the check cache entry again (design D7). Verify with tests that the header's counts do not change, that a package without other work gets a row, and that a second `outdated` after a removal uses the stored entry.

## 3. Documentation and gate

- [x] 3.1 Update the `outdated` and `update` sections of `README.md`, and remove the sentences that say GitMv packages print no `-> removed` lines and that an older `bun-bin` stays. Verify against the `project-docs` delta, and that `grep -n 'do not print' README.md` finds no such sentence.
- [x] 3.2 Run `just check`. Verify that it passes with no new coverage exception, disabled warning, or stan or weeder change.

## 4. First real removal

- [x] 4.1 Run `just run outdated dev-lang/bun-bin`. Verify that it prints one `-> removed` line for each version from 1.1 that is neither the newest nor pinned, and none for the others. On 2026-12-28 the leftovers were 1.3.14 and 1.4.2.
- [x] 4.2 After the operator approves the removal and its push, ask them to run `just run update dev-lang/bun-bin` on their TTY. Verify that:
  - the run printed the same `-> removed` lines as 4.1;
  - `git -C ../mndz-overlay show --stat HEAD` has the subject `dev-lang/bun-bin: prune obsolete ebuilds` and touches only the removed ebuilds, their cache files and the package's `Manifest`;
  - the newest and the pinned version are still there, and the branch is level with its upstream.
- [x] 4.3 Run `just run outdated dev-lang/bun-bin` again. Verify that it prints no `-> removed` line.

## 5. Final check

- [x] 5.1 Run `just check` and `openspec validate remove-leftover-versions --strict` on the finished tree. Verify that both pass.

## Workflow follow-up

- Sync the deltas into the living specs and archive this change (`/mndz-openspec-finish`).
- Still owed after that: the general scheme for ebuilds per release channel and architecture.
