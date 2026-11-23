# Design

## Context

All causes sit in test fakes, fixtures, and test process setup; nothing under `src/` changes. See `proposal.md` for the failure rates and the reasons for the change.

Facts that shape the approach:

- tasty runs tests in parallel inside one process, so a shared run id collides inside a single process as well as across processes. A per-process temp root alone does not fix that.
- The run root is `<TMPDIR>/mndz/overlay-manager/<run-id>/`, with `TMPDIR` resolved by `resolveTempRoot` (usable `$TMPDIR`, else the process default). The `temp-workspace` spec already says `TMPDIR` hosts the workspace, so a test process that sets `TMPDIR` once is using documented behavior.
- Hard-fail retention is a product requirement (`temp-workspace`), so the leak cannot be fixed by per-test cleanup of run roots.
- `test/Main.hs` re-enters the test binary for probes (`takeGpgSessionSupervisor`, `takeSshSessionSupervisor`, `Gpg.takeGpgTtyProbe`, `Priority.takePriorityProbe`). Probe processes must not set up a temp root.
- gpg-agent and ssh-agent sockets are `AF_UNIX` paths, limited to 107 bytes plus the terminating NUL. The longest socket under a run root is `gpg-home/S.gpg-agent.extra`, which is 83 bytes under `/tmp` today.
- The overlap test's fake `goAddAndCommit` waits on an `MVar` while the real code holds the overlay lock (`signedOverlayCommit`). bun-bin's last file step, `egencacheUnitPaths`, takes the same lock, so the ensure thread never starts and the test deadlocks. A sibling test, `testGrokBuildBinOverlapsEnsure`, already gates grok in the fake ebuild runner instead.

The reference hunks were built and soaked in a scratch copy of the manager at `8469408` and are saved in the wiki handoff evidence, outside this repository. They were validated, not reviewed, so each is re-run in this change.

## Goals / Non-Goals

**Goals:**

- Remove the four observed test flakes (overlap deadlock, shared run id, `testReadyOrder` race, `testWaitStatuses` race) and the run-root leak into the real temp root.
- Keep each test proving what it proved before.
- Make a test run self-contained with respect to temp files, and say so in `CONTRIBUTING.md`.
- Back every claim with a measured failure rate before and after, not with code reading alone.

**Non-Goals:**

- Any change under `src/`, including the ensure-thread hang (handoff B).
- A tasty `--timeout` or other gate change (handoff C).
- Changing other short-sleep ordering barriers without a failing soak.
- Removing existing entries in the real `/tmp/mndz/overlay-manager`.
- Making the Gastown tests safe for several simultaneous test processes beyond what the per-process temp root already gives.

## Decisions

### D1. Fix the overlap deadlock by gating grok in the fake ebuild runner

The wait moves from the fake commit into the fake `usdEbuildRunner`, for grok-build-bin only. That step runs after the tree-lock step and before egencache and the commit, so it holds neither lock. New order: `ensure-start`, grok's Manifest, egencache and commit, `ensure-end`, then bun-bin's delayed commit. The five assertions are unchanged.

- Alternative: raise `usdJobs`. Rejected: the test needs two jobs (grok holds one slot while waiting, bun-bin needs the other), and a larger count only hides the lock order.
- Alternative: drop the wait and assert ordering from timestamps. Rejected: weaker, and it makes the test time-dependent.
- A comment at the gate records the three facts that make the deadlock return if broken: it must hold neither the tree lock nor the overlay lock; the test needs two jobs; `testGrokBuildBinOverlapsEnsure` is the precedent.

### D2. Fresh run id in `baseSpine`, set once per test

`baseSpine` calls `newRunId` instead of the shared literal. No Waves assertion depends on the fixed id. The same literal in `Test.TempWorkspace` and `Test.Ecosystems` is a pure-function input and stays. Tests that already pass their own ids stay.

- Alternative: serialize the Waves group. Rejected: it hides the collision and slows the suite.

### D3. One temp root per test process, set in `main`

`main` creates one directory with `withSystemTempDirectory`, sets `TMPDIR` to it once, runs `defaultMain`, and removes the directory when `defaultMain` exits. This happens only inside the branch that is not a probe re-entry, so probes are untouched. Child processes the tests spawn inherit the variable. `mkTestApplyEnv` needs no change: its leak disappears with this.

- Alternative: per-test `TMPDIR`. Rejected: the variable is process-wide, so concurrent tests would race on it. Setting it once before any test runs avoids that.
- Alternative: per-test cleanup of each run root. Rejected: it fights the `temp-workspace` hard-fail retention requirement.
- Name length: the directory template is short (about `omt`) so `AF_UNIX` socket paths stay under the limit. The handoff's `om-test-process` template puts the longest socket at roughly 108 to 111 bytes, which is at or over the limit and would pass only through gpg's `/run/user` fallback. The longest socket path is measured once during validation (no permanent test).
- A run killed by SIGKILL leaves its one directory behind. That is accepted and documented.

### D4. `testReadyOrder`: wait for the first step to hold the slot

The `slot.wait` span-start hook fires when a step is queued, not when it is granted. The first step now announces that it holds the slot, and the test waits for that before queueing the next. The pool is correct; the test was wrong. `testReadyPack` uses the same hook but was not found flaky, so it is not changed.

### D5. `testWaitStatuses`: wait for the gate's status instead of sleeping

`ghGate` registers the wait edge atomically, then reports "waiting at gate for <dep>", then blocks. If the dependency goes terminal before the edge is registered, no wait is reported and the first assertion fails. The test signals an `MVar` from the status callback and waits for it before the dependency is released, replacing the 30 ms sleep. This is reasoned from `ghGate` and is proven by a delay-injection spike like D4's, not by reading alone.

### D6. Gastown tests use the per-process temp root

`testNoWrite` and `withCopied` stop using fixed `/tmp/gastown-gate-*` paths and use `withSystemTempDirectory`, which honors the per-process `TMPDIR` from D3 and cleans up on failure as well as success. This was not tried in the scratch soak, so it gets its own soak.

- Alternative: leave the fixed paths. Rejected: they collide when more than one test process runs, and D3 makes the fix free.

### D7. Documentation

`CONTRIBUTING.md`'s Tests section gains the facts from the `project-docs` delta: the suite sets its own `TMPDIR`, removes it on exit, and a killed run can leave only that one directory.

## Risks / Trade-offs

- **[A signing test passes only through gpg's fallback socket]** → Short template and a one-time measurement of the longest socket path under the per-process root (D3).
- **[Gastown change is unsoaked]** → A Gastown group soak is part of verification (D6).
- **[Soaks load the machine, and the operator's `update` runs share it]** → Run soaks one after another at `nice 19` with a scratch `TMPDIR`, one `HPCTIXFILE` per process, and recorded pids (never `pkill -f`).
- **[A pristine baseline for the full suite is statistically weak]** → It is still measured first (about 1 failure expected in 30 runs); each flake is also claimed against its own baseline.
- **[`just check` runs HPC-instrumented tests]** → A shared `.tix` file fails at exit and looks like a test failure, so harness runs use their own `HPCTIXFILE`.
- **[Test-only code is in the stan and weeder HIE tree]** → Run the release build and the full gate, and keep unused imports out.

## Migration Plan

No data or operator migration. Apply in order, running the harness after each step: fresh run id, per-process `TMPDIR`, overlap gate, `testReadyOrder`, `testWaitStatuses`, Gastown, then the documentation. Rollback is reverting the test-only commit. The existing entries in `/tmp/mndz/overlay-manager` are not touched.
