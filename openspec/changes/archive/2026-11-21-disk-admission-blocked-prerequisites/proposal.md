# Proposal

## Why

A space-constrained `update` can suspend indefinitely with every execution slot free. Disk admission decides whether a waiting request can ever be satisfied by asking whether some running or eligible package could release capacity. It treats any package without a reservation as able to run. That is false for a package that is withheld by something disk admission cannot see.

Concrete chain: package A finishes staging, keeps its files, and waits at its smoke gate for package B. B is a full-path package held back until the shared materialize image is ensured. The final ensure waits for node-gyp's file work. node-gyp needs more free space than is available because A's retained staging occupies it. Disk admission follows A to B, finds no reservation for B, counts B as runnable, and keeps node-gyp waiting. A waits on B, B waits on the image, the image waits on node-gyp, and nothing can change the state. The `disk-space-preflight` requirement "Disk-limited forward progress" says such a stall must be reported and the affected work failed, not waited on forever.

The same hole exists without the image. A consumer withheld until an overlay provider commits, or bun-bin's signed commit delayed until the image is ensured, is also unreserved yet blocked. Edges that a delayed bun-bin unit records at its gate are dropped, because it no longer holds a reservation when it gates. A spike against the real admission code confirmed that a hang and a legitimate wait are indistinguishable to disk admission, so the fix must supply the missing information from the scheduler.

## What Changes

- Disk admission learns about prerequisites that are not disk reservations: the shared image, the file work the image waits on, overlay-provider commits that withhold consumers, and the delayed bun-bin commit. A package blocked this way no longer counts as able to release capacity, while genuinely eligible unreserved packages still do.
- Wait edges are tracked per package, independent of reservations, so a package that gates without holding a reservation still contributes its edges.
- When no running or eligible work can release enough capacity, the requester that cannot proceed is failed, the run reports the stall, and affected rows settle, as the existing requirement already prescribes. Independent packages continue.
- The stall report names the chain from the requester through the image or provider to the package that retains staging, and lists retained bytes per holder, in addition to the existing fields.
- Waiters still wake whenever eligibility changes: a prerequisite clearing, a package settling, or a reservation ending.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `disk-space-preflight`: gains a requirement that blocked packages cannot release capacity (with scenarios for an image-withheld dependency, a withheld consumer, a delayed commit, a gate wait without a reservation, an eligible package, and readiness waking waiters) and a requirement that the stall report names the prerequisite chain and per-holder retained bytes. The existing "Disk-limited forward progress" requirement is unchanged and these build on it.

## Impact

- Code: `src/Update/DiskSpace.hs` (admission state, the runnable decision, the stall message, a registration entry point), `src/Update/Apply.hs` (`runAdmitPool` registers and clears prerequisites), and the existing wiring of `Update.Gate` and `Update.AtomClosure` wait callbacks, which keep their signature.
- Tests: unit tests in `test/Test/DiskSpace.hs` and a pool-level test in `test/Test/Apply.hs`.
- Docs: a `CHANGELOG.md` entry. The operator documentation matrix in `project-docs` does not cover an internal admission rule or a stall message, so `README.md`, `CONTRIBUTING.md` and `AGENTS.md` do not change.
- No CLI, configuration or dependency changes.

## Non-goals

- Failing or holding the package that retains staging so another can proceed. A separate exploration covers that. This change keeps the existing rule that the requester without a release path is refused.
- A single wait-for graph shared by the gate, the atom-closure waits and disk admission, or a global no-progress detector. Both are separate explorations.
- Preventing the stall earlier, for example by not retaining staging while waiting on a withheld package.
- An end-to-end `update` test through the real pipeline with a bootstrapping node-gyp. It is a separate test-only follow-up.
- Changes to package targets, version selection, or the image-build space check.
