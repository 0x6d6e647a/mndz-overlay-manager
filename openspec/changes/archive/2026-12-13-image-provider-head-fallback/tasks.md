# Tasks

## 1. Cap recorded overlay-atom versions in the union

- [x] 1.1 In `Update.Materialize.Ensure.ensureDefaultTag`, load the bun-bin, qlot and node-gyp overlay metas before the union. Cap the recorded `nfBun`, `nfQlot` and `nfNodeGyp` at each atom's newest non-live overlay version, and keep the recorded value when the overlay has none (design decision 5). Verify with new `test/Test/Ensure.hs` cases:
  - a recorded bun 1.4.6 with overlay 1.4.5 builds a recipe with `>=dev-lang/bun-bin-1.4.5:0::mndz` and records 1.4.5;
  - the same sidecar still reuses when every other check passes;
  - a missing atom keeps today's unsatisfiable error;
  - the existing union, newer-qlot and newer-node-gyp tests pass unchanged.

## 2. Settle image providers in the scheduler

- [x] 2.1 Replace the files result in `Update.Apply.runAdmitPool` with per-provider settlement (`ProviderOk`, `ProviderFailedClean`, `ProviderFailedDirty`) and a `failedProviders` set, keeping the pending-set MVar and the disk-admission edges in step (design decision 1). Verify the scheduler stall tests in `test/Test/Apply.hs`: stall release passes unchanged; the image-stall and delayed-commit-stall tests keep G's stall report and now expect the image waiter and the delayed commit to run, since a refused provider that rolls back is a clean failure; a dirty-stall variant still fails the waiters.
- [x] 2.2 Add the clean check: `goPathsDirty` on the provider's package directory and its md5-cache pathspec, under the overlay lock, after the provider's unit returns. Route `bootstrapMissing` and a node-gyp bootstrap-image failure through it (design decision 2). Verify with tests that stub `goPathsDirty` clean and dirty.
- [x] 2.3 Move bun-bin's image signal after `gatePendingGitMv` passes, register its commit's wait on the image only after the gate, and settle a failed bun-bin gate through the clean check (design decision 3). Verify:
  - a test where bun-bin's gate is still running shows the image ensure has not started;
  - after a pass, the image ensures and the delayed commit follows;
  - after a failure, the image ensures and withheld Bun consumers still fail with the overlay-provider message.
- [x] 2.4 Add the waiter message helper next to `overlayProviderCascadeMessage` and use it in `failEnsureWork` and `meImagePrerequisiteFailed` for `ProviderFailedDirty` (design decision 6). Verify a dirty-provider test: each waiter's message names the provider and its paths and contains neither the provider's diagnostic nor `held in`, and no held entry is requested for waiters.
- [x] 2.5 Replace `testFailedGateKeyClearsImage` with tests covering:
  - a node-gyp gate key that fails with a clean rollback, where Cargo-only, Go and Npm waiters run and succeed while node-gyp keeps its own held outcome;
  - the same at one execution slot and at several;
  - a failing qlot gate key with an SBCL waiter;
  - a disk waiter that keeps the image counted as a prerequisite that can progress after a clean failure.

  Verify with `just coverage Apply`.

## 3. Ensure floors and reporting in the spine

- [x] 3.1 Pass `failedProviders` to the image ensure. In `Update.Spine.runEnsure`, drop the failed providers' plan and classify results and those of the consumers withheld on them before reading floors, and send ensure status only to surviving keys (design decision 4). Verify with unit tests:
  - a failed bun-bin drops opencode's hypothetical Bun floor and reads bun-bin from the overlay;
  - a failed qlot reads 1.8.4, not the planned 1.8.5;
  - an empty set yields exactly today's floors.
- [x] 3.2 Log one warning per failed provider when ensure proceeds, naming the provider, its planned version and the `HEAD` version (design decision 7). Verify a test that captures the warning for node-gyp 13.2.0 to 13.1.0-r1.
- [x] 3.3 Set the `image` run counter to `failed` when ensure returns an error and when its prerequisite fails. Verify a test that reads the counter after a dirty provider and after a failed ensure, and that a successful run still records `built`, `reused` or `not-needed`.
- [x] 3.4 Update README lines 41 and 47 (final image and provider ordering): the image waits for each provider to settle, falls back to `HEAD` after a clean failure, and bun-bin's gate now precedes the image. Check the text against the scenarios in the `ensure-materialize-image` and `update-apply` deltas.

## 4. Integration and release checks

- [x] 4.1 Run `just check` (hk check) and `openspec validate image-provider-head-fallback --strict`. The only accepted warnings are the existing long MODIFIED requirement texts.
- [x] 4.2 Run a live `update --exclude 'codex codex-acp codex-as-mcp'` while handoff 4.6 still holds node-gyp, or add `openspec rulesync` to the exclusions to skip their nodejs prefix rebuilds. Verify that:
  - node-gyp is held with its own error;
  - the fallback warning names 13.1.0-r1;
  - the `image` counter is `built` or `reused`;
  - cargo-update, hk, mise, usage, dolt, crush, beads, autolith and the craft apps each run their own gates and publish or hold on their own evidence.

  Record the run id and outcomes in the wiki handoff section 8.
- [x] 4.3 Review the four deltas against the living specs for merge completeness, including the `update-apply` hard-fail class list and the README `update` sections. Mark the change complete only after 4.1 and 4.2 pass.

## Workflow follow-up

- Merge the deltas into the living specs during finalization and validate the merged capabilities.
- Record "the image never waits on successful providers" (latency) as a follow-up in the wiki handoff.
