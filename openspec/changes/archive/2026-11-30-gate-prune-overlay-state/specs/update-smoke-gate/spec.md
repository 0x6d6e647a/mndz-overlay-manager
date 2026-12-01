# Spec Delta

## MODIFIED Requirements

### Requirement: Gate order within a unit

A PV unit SHALL run in this order: prepare inputs (build and seed distfiles, obtain published assets for reuse, or rename for GitMv); write the ebuild, run `ebuild … manifest`, check Manifest digests against local inputs, and run package `egencache`; run the smoke gate on the per-unit snapshot, staging distfiles to publish; publish and verify assets (full path, per `assets-publish`); create the signed commit; push (per `overlay-push`). A PV unit SHALL NOT reach a later step after an earlier one failed.

#### Scenario: Manifest precedes publish

- **WHEN** a full-path unit runs
- **THEN** its Manifest is regenerated from the locally built distfile before the gate and before any assets sidecar, commit, push, or release for that unit

#### Scenario: Gate failure stops the unit

- **WHEN** a unit's gate fails
- **THEN** the unit performs no assets publish, verification, overlay commit, or overlay push

### Requirement: Gates wait for overlay dependencies updated in the same run

A PV unit's gate SHALL wait while any other package that is selected in this run, still has work in progress, and is named by an atom in the `DEPEND`, `BDEPEND`, `RDEPEND`, `IDEPEND`, or `PDEPEND` of the unit's rewritten ebuild. A prune unit's dependencies are specified by its own requirement. Work in progress means not yet committed, failed, held, or soft-skipped. Only the gate waits; earlier steps SHALL NOT. A waiting unit SHALL NOT hold a package job slot.

#### Scenario: Dependent waits at its gate

- **WHEN** `update codex codex-acp` runs and `codex-acp`'s rewritten ebuild depends on `dev-util/codex`
- **THEN** `codex-acp` may build its crates tarball while `codex` builds
- **AND** `codex-acp`'s gate does not start until `codex` has committed or failed

#### Scenario: Unselected dependency does not wait

- **WHEN** `update codex-acp` runs without `codex` selected
- **THEN** `codex-acp`'s gate does not wait on `codex`

### Requirement: Ebuild not keyworded for the host fails the gate

When a PV unit's PV would be skipped by `smoke` because its `KEYWORDS` lack the host architecture, the gate SHALL fail. The message SHALL name the missing keyword.

#### Scenario: amd64-only package on arm64

- **WHEN** the host is arm64 and `dev-util/codex-0.164.0` has `KEYWORDS="-* ~amd64"`
- **THEN** its gate fails naming `arm64`
- **AND** nothing for that unit is published or committed

### Requirement: Gate runs are the new PV per lane ceiling

A PV unit's gate SHALL consist of the smoke runs that the `smoke` command would plan for the unit's PV alone. That is one run per distinct lane ceiling the PV serves, or one run when it serves no lane, with the checks of the package's smoke definition. Other on-disk versions SHALL NOT be run for a PV unit. The gate passes only when every one of its runs passes.

#### Scenario: Two lane ceilings

- **WHEN** the unit's PV `dev-util/beads-1.3.5` serves the plain Go lane (ceiling `1.26.11`) and the tilde lane (ceiling `1.27.4`)
- **THEN** the gate runs `dev-util/beads-1.3.5` twice, once per ceiling, and passes only if both pass

#### Scenario: Older versions are not run

- **WHEN** a PV unit is gated and `dev-util/beads-1.0.4` is also on disk
- **THEN** the gate does not run `1.0.4`

### Requirement: Gate prerequisites are set up only when work exists

When at least one unit needs work, including a prune-only unit, `update` SHALL verify the smoke prerequisites before any overlay mutation or materialize `docker build`. These are Docker 28.0 or newer and the containerd image store. Failure SHALL exit with status `1` naming what is missing. When no unit needs work, `update` SHALL NOT check them, build the smoke image, or take a tree snapshot.

#### Scenario: Old engine with work

- **WHEN** a package needs work and the Docker engine reports version `27.5.1`
- **THEN** `update` exits with status `1` naming `28.0` before mutating any package

#### Scenario: Nothing to do

- **WHEN** no selected package needs work
- **THEN** `update` neither inspects the Docker engine version for smoke nor builds the smoke image

### Requirement: Smoke image, snapshot, and probe are ready before the first gate

When at least one unit needs work, including a prune-only unit, `update` SHALL ensure the smoke image, take one tree snapshot for the command, and run the sandbox probe, as specified by `smoke-image` and `smoke-environment`. This MAY overlap materialize image ensure and phase-1 work, and SHALL complete before the first gated run. On failure, units not yet started SHALL NOT start. Units already in progress SHALL hard-fail.

#### Scenario: Probe fails mid-run

- **WHEN** the sandbox probe fails while a GitMv unit has already renamed its ebuild
- **THEN** that unit hard-fails without being committed and no further unit starts
- **AND** the command exits with status `1`

## ADDED Requirements

### Requirement: Prune gates test the retained candidate package

A prune unit SHALL gate its candidate after Manifest and package cache regeneration, before signing. It SHALL plan every retained non-live PV of the pruned package from that candidate using standalone smoke host and lane rules. Each host-runnable planned run SHALL pass; planning failures SHALL fail the gate. Host-keyword skips SHALL be recorded, and zero host-runnable PVs SHALL fail the gate naming the host keyword.

#### Scenario: Exact pin and two ceilings

- **WHEN** a candidate retains an older PV for an exact pin and a newer PV serving two distinct host ceilings
- **THEN** the older PV receives its standalone smoke fallback run and the newer PV runs once per distinct ceiling
- **AND** every runnable run must pass before the prune commit

#### Scenario: No runnable retained PV

- **WHEN** every retained non-live PV lacks the host keyword
- **THEN** the prune gate fails naming the host keyword and the prune unit is held

#### Scenario: Runtime floor exceeds host ceilings

- **WHEN** a retained host-keyworded PV cannot be planned because its floor exceeds every host ceiling
- **THEN** the prune gate fails without treating that PV as a keyword skip

### Requirement: Prune gates wait for retained dependencies

A prune gate SHALL wait on the union of selected in-progress overlay dependencies of its retained PVs being gated, under the existing gate wait, cycle, and execution-slot rules. The gate SHALL refresh and validate the candidate after waiting and use that candidate for all runs.

#### Scenario: Different retained dependencies

- **WHEN** two retained PVs depend respectively on selected packages A and B that are still in progress
- **THEN** the prune gate waits for both outcomes without holding a package execution slot

### Requirement: Prune gate uses the exact deletion candidate

Every prune run SHALL use the same read-only candidate tree of committed parent plus the prune unit's exact ebuild, Manifest, and cache changes, including deletions. Unrelated worktree and index changes SHALL be excluded. Existing closure and stale-gate rules SHALL apply before signing. Prune SHALL stage and publish no assets.

#### Scenario: Concurrent work is excluded

- **WHEN** another package has uncommitted edits during a prune gate
- **THEN** the gate sees that package at the committed parent and sees the prune deletions

#### Scenario: HEAD changes after the gate

- **WHEN** the latest closure-valid candidate differs from the gated tree before signing
- **THEN** the prune is deferred without signing or automatically rerunning smoke
