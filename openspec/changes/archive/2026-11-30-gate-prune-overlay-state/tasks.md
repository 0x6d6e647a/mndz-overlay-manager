# Tasks

## 1. Gate planning and scheduling

- [x] 1.1 Represent PV and prune gate identities without a fabricated PV; extend tests to verify existing PV requests remain unchanged and prune carries no assets.
- [x] 1.2 Reuse smoke planning on the candidate's retained non-live PVs, keywords and lanes; test exact-pin retention, distinct and equal ceilings, fallback runs, keyword skips, zero runnable PVs, and runtime-floor plan failures.
- [x] 1.3 Wait for the union of retained dependencies and re-evaluate after candidate refresh; test dependency outcomes, cycle detection, released execution slots, and a changed candidate dependency set.
- [x] 1.4 Prepare smoke prerequisites for prune-only work while preserving the no-work fast path; test preflight failure before mutation and image/probe readiness before the gate.

## 2. Hold and interruption recovery

- [x] 2.1 Add the distinct prune hold path and versioned metadata, patch, and available logs; test coexistence and compatibility with PV holds, empty asset data, and deletion patch application.
- [x] 2.2 Register prune recovery before deletion and update tracked paths and logs through preparation and gate; test interruption during deletion, Manifest, cache, and smoke, including earlier commits and unrelated edits.
- [x] 2.3 Hold on gate failure and publishing halt, rolling back only after complete capture and when safe; test failed hold writes, unsafe restoration, affected path diagnostics, and ordinary preparation failure policy.

## 3. Prune apply integration

- [x] 3.1 Route prune through Manifest, package egencache, exact candidate capture, gate, signed commit, and push with no assets publication; extend Materialize and GatedPublish tests to assert event order and prune-only success.
- [x] 3.2 Preserve existing closure, stale-gate, and lock rules; test concurrent unrelated staged and unstaged work, deleted paths in the smoke snapshot and committed tree, changed HEAD rejection or deferral, and identical-tree acceptance.
- [x] 3.3 Test mixed work with a successful earlier PV commit followed by successful and failed prune gates; assert separate Git trees, preserved prior commit, no prune publication, and relevant logs.
- [x] 3.4 Update operator documentation required by `project-docs` for prune-only smoke prerequisites, retained-version coverage, and possible multiple-run cost; verify descriptions against the resulting behavior.

## 4. Integration verification

- [x] 4.1 Reconcile affected delta requirements with living specs, including PV-only wording, prune recovery, and a terminology/SoT scrub; verify all five affected capabilities are consistent.
- [x] 4.2 Validate the change and affected specs with OpenSpec and run `just check` (including `hk check`); mark tasks complete only after their relevant gates pass.
