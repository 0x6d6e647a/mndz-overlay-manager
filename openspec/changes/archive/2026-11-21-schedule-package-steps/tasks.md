# Tasks

## 1. CLI, runtime and tool settings

- [x] 1.1 Resolve command applicability and independent explicit/default counts in CLI.Parser and Main. Test every command, including commands accepting none, omitted and nonpositive values, explicit values above CPU count, one detected CPU, and config-free help.
- [x] 1.2 Pass resolved counts and sources through normal entry points. Test eight-CPU update defaults of 2/4/4, standalone smoke on 64 CPUs with four slots and 16 make workers, explicit egencache counts on both paths, unchanged Go work budget and crate extraction.
- [x] 1.3 Wire runtime MAKEOPTS and all DepsAndAssets tar/xz paths including snapshot, Uv and Pdm packs. Verify reused and operator images, independent pack threads, one-thread block behavior and unchanged Docker recipe settings.
- [x] 1.4 Update top-level and command help, README examples and release notes together. Exercise the documented invocations and verify immediate rejection of inapplicable flags and zero legacy fallback.

## 2. Update scheduling

- [x] 2.1 Adapt the existing planning/admission pool into ready steps with per-key exclusion, resource grants, provider/disk priority and oldest-ready tie-breaking. Test capacity, ordering, cancellation and eventual progress in a bounded batch.
- [x] 2.2 Dispatch prerequisite file work, shared image builds, materialize and pack at stage boundaries. Verify cold and reused images with one and two slots, provider file-before-build and commit-after-build ordering, and one active compressor across ecosystems.
- [x] 2.3 Charge publication, signed writes and executing background pushes through completion. Test slow push and halt paths at one slot and check queued work yields, commit locks remain exclusive, no double acquisition occurs and the command drains the final push.

## 3. Smoke and update gates

- [x] 3.1 Dispatch standalone smoke by package key after session setup. Test overlapping independent packages, serial PV and plain/tilde order, single-slot stable order, failure aggregation and per-run log attribution.
- [x] 3.2 Dispatch eligible gated packages on ordinary slots after dependency settlement. Verify snapshot contents after provider commit/failure, cycles, blocked planned-provider consumers, one-slot pack exclusion and gate-before-publish ordering.
- [x] 3.3 Exercise production shared dependency-cache behavior with disposable cold volumes. Verify successful binary reuse by a fresh offline consumer after duplicate concurrent builds and after one builder is killed. Test interrupting multiple gates preserves correct holds and cleans their containers.

## 4. Disk admission and observability

- [x] 4.1 Extend DiskSpace and admission with atomic per-device accounting across stage transitions. Test same-device roots, concurrent admissions, sequential PV peaks, cross-device copies, retained failed files and no double counting after allocation.
- [x] 4.2 Test constrained A→B staging with one slot, known-provider-first admission, late dependency with no possible release, and an unrelated running or eligible C that can free space. Assert diagnostics name affected work, device and byte counts and independent work continues.
- [x] 4.3 Update progress and metrics for execution/disk waits, per-setting sources, per-gate storage observations and ENOSPC attribution. Verify old records remain readable and describe the limits of smoke storage estimates in the README.

## 5. Integration and shipping evidence

- [x] 5.1 On isolated worktrees, controlled publication endpoints and disposable caches, compare successful full updates at 1, 2 and 4 slots with fixed make and xz settings, then repeat at shipped defaults. Cover independent and dependency-heavy batches and cold/warm images. Include an 8-slot scaling check on suitable hardware. Record versions, hardware, repetitions, outcomes, final push time, peak disk by device, pack idle and gate waits.
- [x] 5.2 Evaluate the two-slot default using end-to-end results; report limitations, inspect failures separately and obtain a design update if the evidence warrants changing defaults.
- [x] 5.3 Check the proposed merged specification for stale singleton-gate, uncharged-build and single-count requirements. Validate the change with `openspec validate schedule-package-steps --strict` and pass `just check` before shipping.

## Workflow follow-up

- Sync the validated deltas to the living specifications and archive after implementation and review.
