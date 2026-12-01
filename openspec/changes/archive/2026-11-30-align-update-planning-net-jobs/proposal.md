# Proposal

## Why

`update-command` says the `update` plan phase is bounded by `--jobs`. `cli-concurrency` (package execution slots, with an eight-processor example), `update-apply` (check and plan stay outside the ebuild exclusion), `cli-help`, the README and the help text all say planning is bounded by `--net-jobs` and that `--jobs` bounds executing steps. The code follows the net-jobs contract: `Update.Spine` passes the resolved net jobs to both package planning and the Cargo plan check. The one dissenting requirement misleads anyone reading the spec to decide how a new planning step should be limited, and no test exercises the independence of the two limits at the `update` entry point.

## What Changes

- Reword the plan-phase requirement in `update-command` so package-level planning is bounded by the resolved `--net-jobs`, with `cli-concurrency` as the owner of options, config keys and host-derived defaults.
- State in the same requirement that `--jobs` bounds executing update steps after planning, that nested Go planning keeps its own limiter at twice net jobs, and that planning stays outside the apply ebuild exclusion. The requirement does not prescribe ordering among equivalent plan jobs.
- Add a `runUpdatePhases` regression test with independent jobs and net jobs, so a wiring regression in `Update.Spine` fails a test.
- Record the audit result for `cli-help`, `project-docs`, README, CONTRIBUTING and the help text: no user-visible text contradicts the contract, so none is edited.

No runtime behavior changes. The planning/apply boundary, check-cache behavior and phase metrics are untouched.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `update-command`: the plan-phase requirement assigns plan concurrency to resolved `--net-jobs` instead of `--jobs`.

## Impact

- `openspec/specs/update-command/spec.md` (via the delta spec, synced at archive).
- `test/Test/Waves.hs` (new test and a harness variant with independent counts), possibly a shared peak-concurrency fetcher helper from `test/Test/CheckPlan.hs`.
- No change to `src/`, README, CONTRIBUTING, AGENTS or CLI help text.

## Non-goals

- Changing how `--jobs`, `--net-jobs` or their defaults resolve (owned by `cli-concurrency`).
- Restating the net-jobs contract in `cli-concurrency` or `update-apply`, which already carry it.
- Asserting the nested Go work budget at the `update` entry point. The budget is built outside `Update.Spine`, and `cli-concurrency` and its existing tests already cover it.
- Prescribing the order in which equivalent plan jobs are admitted.
- Changing package targets or version selection.
