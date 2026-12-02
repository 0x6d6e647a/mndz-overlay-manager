# Tasks

## 1. Relocate quality-tool configuration

- [x] 1.1 Move the three configs to `.config/hk.pkl`, `.config/stan.toml`, and `.config/weeder.toml`. Update HK to pass the explicit Stan and Weeder config paths. Verify that the old paths are gone and that the analyzer baseline files and release HIE arguments match their prior contents and values.
- [x] 1.2 Update `CONTRIBUTING.md` and `AGENTS.md` with the new paths. Verify that the documented direct analyzer commands use the same paths as the HK steps and that both guides refer to the current config locations.

## 2. Verify the workflow

- [x] 2.1 Run `env -u HK_FILE hk check --plan --all` and verify HK discovers the relocated configuration and includes both analyzer steps. Verify the pre-commit plan uses the same gates.
- [x] 2.2 Run `just check` and `openspec validate move-quality-configs --strict`. Confirm the full gate and change validation succeed.

## Workflow follow-up

- Sync the `project-docs` delta into the living spec when archiving. Verify the Stan baseline requirement points to `.config/stan.toml`.
