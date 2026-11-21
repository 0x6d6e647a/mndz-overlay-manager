# Design

## Context

See `proposal.md` for motivation and `specs/disk-space-preflight/spec.md` for the required behavior. This section records only the current mechanics that constrain the approach.

- `tryDiskAdmission` (`src/Update/DiskSpace.hs`) decides, when a request does not fit, between waiting and refusing. A request waits when some package holding a reservation is _runnable_, and is refused otherwise. A package is runnable when it is not itself waiting and every package it depends on is runnable. A package with no reservation is runnable by default (`maybe True`).
- The only edges the decision sees are `dcDependencies`, stored inside `DiskClaim`. They are written by `diskGateWait`, which `Update.Gate` and `Update.AtomClosure` call around their waits. `diskGateWait` adjusts the package's claim, so it does nothing for a package that holds none. bun-bin's delayed gate runs after its disk unit has ended, so its edges are lost.
- Scheduler state lives in `runAdmitPool` (`src/Update/Apply.hs`), which every mutate path reaches through `applyOverlayFromPlan`. It owns the work channel, the withheld-consumer map, the image waiters (`ensureWork`), the gate keys whose file work the final ensure waits on (`signalGateDone` and `filesReady`), and bun-bin's delayed commit. Disk admission has no view of any of it.
- Every edit to admission state goes through `editAdmission`, which bumps a generation counter. Waiters sleep until the generation changes and then re-evaluate. This already provides the wakeup behavior the spec requires, provided every change in eligibility is an edit.
- A spike against the real admission code showed that a package blocked elsewhere and a package that is merely queued look identical to the decision. Nothing inside `DiskSpace.hs` can distinguish them without new input from the scheduler.

## Goals / Non-Goals

**Goals:**

- Give admission the minimum extra information it needs to treat a blocked package as unable to release capacity.
- Keep the existing wait callbacks, their signatures and the refusal rule unchanged.
- Make every change in a package's blocked state wake waiters.
- Report the chain and per-holder retained bytes.

**Non-Goals:**

- Choosing a different victim than the requester, a shared wait graph, or a global no-progress detector (see the proposal's non-goals and the separate handoffs).
- Changing how or when packages are scheduled, or the image-build space check.
- A Waves-level end-to-end test (separate follow-up).

## Decisions

### Two package-keyed edge maps, outside the claims

`DiskClaim` keeps only byte accounting (start, copy and fetch demand, retained bytes). Edges move to `AdmissionState` as two maps keyed by node:

- _waits_: edges a package records around its own gate or atom wait, written through the existing `diskGateWait`, cleared by the waiter when the wait ends and by unit cleanup.
- _blocked_: prerequisites the scheduler registers for packages that have not started or are held back.

A node is either a package or the shared image. The runnable decision unions both maps, treats a node in the waiting set as not runnable, and treats a node with no edges as runnable. Claims remain the roots of the search ("could anything holding capacity finish"), exactly as now.

Alternatives considered:

- _Keep edges in the claim._ Needs a stub claim for packages that gate without a reservation, which blurs what a claim means.
- _One map shared by both writers._ A waiter clearing its own wait (`Set.empty`) would overwrite a scheduler registration for the same package. The two writers act at different times today, but a shared slot makes that an unchecked invariant. Two maps cost a union in one place.

`diskGateWait admission key deps` keeps its type, so `Gate`, `AtomClosure` and their tests do not change. Removing `dcDependencies` touches only `DiskSpace.hs`, the only module that reads it.

### One registration entry point that replaces a node's blockers

A single function sets the scheduler-registered blockers of one node, replacing the previous set; an empty set clears. It runs under the admission lock through `editAdmission`, so each registration or clearing bumps the generation and wakes waiters. Registering a late edge after a waiter has already gone to sleep is therefore safe: the waiter re-evaluates and can find the stall then.

### What the scheduler registers

All registration is in `runAdmitPool`, so it has one owner.

| Package or node | Blocked on | Registered | Cleared |
|---|---|---|---|
| Each image waiter (`ensureWork`) | the image | before workers start | when the ensure releases it, or when `failEnsureWork` fails it |
| The image | each gate key whose file work is still pending | before workers start | per key when that key's file work ends; all of them if `filesReady` receives a failure |
| Each withheld consumer | its provider | before workers start | when `queueConsumers` releases or cascades it |
| bun-bin with a delayed commit | the image | when its file work ends | just before the delayed commit runs |

`signalGateDone` currently carries no key. It gains the key so the image's blockers shrink one gate key at a time. When there are no gate keys, or `filesReady` is already settled at start, the image has no blockers and image waiters see a runnable image. A gate key that is itself waiting for space counts as waiting, so the chain image to gate key stops there.

Registering before the workers start closes the window in which a request could be evaluated before the scheduler's picture exists.

### The image stops blocking when its file work is done

The image node's blockers are the pending gate keys only. Once `filesReady` resolves, the ensure runs as ordinary running work and will release its waiters, so the image counts as runnable. Treating the image as blocked until the ensure completes would refuse requests during a healthy build and fail work that would have succeeded. A skipped or failed ensure also clears the image waiters' edges.

### Unknown unreserved packages stay runnable

The default is unchanged. A package with no reservation and no registered edges is treated as eligible. The alternative, requiring packages to register as eligible, fails closed but would refuse legitimate waits if any route to the channel went unregistered, and bun-bin's delayed commit would need the same special case. A missed registration under the chosen design leaves today's behavior (a wait), and each blocker in the table has its own test.

### The requester that finds no release path is refused

Unchanged: the package whose request cannot be satisfied gets the refusal, which flows into the existing failure handling. A refused gate key sets `filesReady` to a failure, so every image waiter fails with that gate key's message, as for any other failure of a gate key. Messages are not wrapped. The rows already show the leading words naming the gate key.

### The stall report

The report keeps its shape and adds the chain and holders:

- "needed by" lists the dependents of the requester, nearest first, found by walking the reverse of the union of both edge maps with a visited set. A direct dependent that holds a reservation renders as before. The image renders as "the materialize image".
- Retained bytes keep their total on the requester's filesystem, followed by the holders with a non-zero amount.

The existing phrases that tests match (for example `dev-util/b needed by dev-util/a`, `free 80 bytes`, `retained 25 bytes`, `outstanding 60 bytes`, `additional demand 50 bytes`, `device 1`) stay as substrings.

### Tests

- Unit tests in `test/Test/DiskSpace.hs`: one stall per blocker (image waiter, image behind a pending gate key, withheld consumer, delayed commit, gate wait without a reservation); the report contents for a chain; clearing a blocker wakes a sleeping waiter; an eligible queued package still lets a waiter wait and be admitted after release; an independent package is admitted; two blockers sharing a requester. Existing tests continue to use `diskGateWait` unchanged.
- A pool-level test in `test/Test/Apply.hs` through `applyOverlayFromPlan`, with a `MutateEnsure` naming an image waiter and a gate key. A fake gate captures the callback the pool wires and records A's wait on B. A's claim must hold bytes while it waits, either through its start reservation or retained staging. Free space comes from an injected probe, and `race` against a timeout turns a regression into a failure. If A's wait cannot be made to happen inside its disk unit with plain plans, use the fake gate path.
- Every unbounded wait in these tests is bounded so a regression fails and does not hang.

## Risks / Trade-offs

- **A missed registration leaves the hang** for that blocker → the inventory is enumerated in one place, and each blocker has a stall test; a future blocker that is not registered fails open, like today.
- **A stale edge could make a package look blocked forever and cause a false refusal** → every clear path is listed in the table, unit cleanup clears a package's wait edges, and tests cover clearing and the wakeup.
- **Extra generation bumps** wake waiters that re-evaluate and sleep again → cheap; registrations happen a handful of times per run.
- **Refusing a gate key fails the whole image cohort** → this matches how any hard failure of a gate key already behaves; holding the retaining package instead is a separate exploration.
- **Lock use**: registration takes the admission lock, which is held only for short in-memory edits and free-space probes, never together with another lock → no new ordering constraint.
- **Behavior stays the same when space is plentiful**: no request waits, so nothing changes outside constrained runs.

## Migration Plan

None. The change is internal to a run; no configuration, stored state or CLI surface changes. Rollback is reverting the change.
