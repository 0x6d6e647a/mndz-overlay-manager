# Tasks

## 1. Select ceilings and expected installations

- [x] 1.1 Share revision-aware ordering across Update.Runtime.Ceilings and Smoke.Plan. Test reversed input order, omitted versus zero revision, r2 versus r10, Rust union ties, distinct smoke runs and unchanged upstream ordering.
- [x] 1.2 Carry eligible Rust providers and separate ceiling, compile-pin and Python slot expectations through Smoke.Ceilings and Smoke.Plan. Test opencode's revision-tolerant pin, strict equality, above-cap rejection and an ordinary Bun floor.
- [x] 1.3 Audit lane-gated ebuild dependencies against the expected atoms. Cover each runtime with representative dependency fixtures and document any explicit absence contract before allowing an exception.
- [x] 1.4 Update README smoke run selection to explain full revisions, equal ceilings and compiler pins. Check the examples against planning tests.

## 2. Configure Portage and resolve narrow exceptions

- [x] 2.1 Replace revisionless ranges in Smoke.Container. Update Test.SmokeContainer assertions for stable plain lanes, exact tilde targets, both Rust masks, overlay and definition accepts, and stable versus testing-only Python slots.
- [x] 2.2 Add timed, non-writing runtime probes after setup. Test native and prefix session identity, mask and USE preservation, target selection, clean success, stable-slot bypass and plain-lane bypass of keyword discovery.
- [x] 2.3 Parse and apply only exact host keyword proposals. Replay the four-library Node.js transcript and prefix output. Test duplicates, wrong architecture, unrecognized exits, mixed changes, failed confirmation and absence of partial writes.
- [x] 2.4 Confirm the Cargo provider during resolution. Test binary preference, source-only ceiling, provider incompatibility, discarded binary exceptions, and no fallback on ambiguous probes or install errors.
- [x] 2.5 Document narrow exceptions and probe cost in README. Compare the documented scope with a fixture where an unrelated testing dependency remains unaccepted.

## 3. Enforce the dependency gate

- [x] 3.1 Query installed atoms in the correct root after dependencies. Test exact revisions, co-installed versions, pins, Rust selection, Python slots, missing runtime and query errors in native and prefix sessions.
- [x] 3.2 Route failures through FailDependencies. Verify no package build follows a mismatch and a failed gate prevents publication in update tests. Check successful logs and concise failure summaries against the spec.
- [x] 3.3 Update README smoke and update sections with verification limits, log contents and hold behavior. Check the documented failure against the fallback fixture.

## 4. Integration and release checks

- [x] 4.1 Recheck managed tree ceilings and run `just run smoke --type all dev-build/node-gyp`. Compare logs with the snapshot, verify configure on successful runs and distinguish the known 26.13.1-r1 prefix build failure from a silent fallback. Keep both lanes enforced.
- [x] 4.2 Spot-check native Go, Cargo, SBCL, pinned and unpinned Bun, Uv and Pdm runs. Record run IDs, installed targets, generated accepts and probe timings where applicable.
- [x] 4.3 Review both deltas against the living specs for merge completeness and stale range language. Run `openspec validate smoke-runtime-lane-ceiling --strict` and `just check` (hk check). Mark work complete only after the relevant gates pass.

## Workflow follow-up

- Merge both deltas into the living specs during finalization, scrub stale wording and validate the merged capabilities.
