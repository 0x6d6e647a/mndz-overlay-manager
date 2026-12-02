# Tasks

## 1. Migrate the hook configuration

- [x] 1.1 Compare the check, pre-commit, and fix plans before and after switching `.config/hk.pkl` to `hk:/Config.pkl`. Confirm equivalent file selections, step order, and commands. Verify `hk validate` with HK 2.15.0, an empty temporary cache, and networking unavailable.
- [x] 1.2 Update the HK prerequisite in `CONTRIBUTING.md` to system-managed HK 2.15.0 or newer and verify it matches the bootstrap instructions.
- [x] 1.3 In a scratch checkout with project-local tools, use a Haskell file with separate staged and unstaged edits. Verify pre-commit restages the formatted version and restores the unstaged edit. Verify standalone `hk fix` formats the worktree without changing the index and `hk check` leaves the source and index untouched.

## 2. Verify the migration

- [x] 2.1 Run `openspec validate migrate-hk-schema --strict` and `just check` from the repository root. Mark tasks complete after the relevant checks pass.

## Workflow follow-up

- When archiving, sync the delta into `git-hooks-quality-gates` and verify the resulting main spec.
