# Proposal

## Why

When an overlay atom that the shared materialize image emerges fails its own update, every full-path unit waiting on that image fails with the provider's error. On 2026-12-12 (run `20261212T111631-0800-2326148.09df`), node-gyp 13.2.0 was held for a Gentoo nodejs bug in its prefix lane. Its rollback restored 13.1.0-r1, yet 16 units failed with node-gyp's gate error and held path without running: 12 of them never use node-gyp, and none needed 13.2.0. qlot has the same coupling. bun-bin has the inverse: its gate runs after the image may already have emerged it, so a held bun-bin can leave `image.json` recording a version the overlay no longer has.

## What Changes

- The final materialize image waits for each selected image provider (`dev-build/node-gyp`, `dev-lisp/qlot`, `dev-lang/bun-bin`) to settle. A provider settles when its gate has passed, or when it has failed and its package directory and package cache are clean against `HEAD`.
- After a provider fails with a clean overlay, ensure runs from the provider's newest non-live version at `HEAD`. Floors are recomputed from units that can still use the image. The failed provider's planned version, its own floors and the floors of consumers withheld on it no longer count.
- bun-bin releases the image only after its gate passes. Its signed commit is still delayed until ensure finishes.
- When ensure unions the recorded satisfies, recorded versions of overlay atoms are capped at the overlay's newest non-live version, so a rolled-back version cannot make a rebuild unsatisfiable.
- When the provider leaves changes in the overlay, each waiter fails with its own message naming the provider and the paths. The waiter does not copy the provider's diagnostic or held path, and gets no held entry. The `image` run counter records `failed` when ensure or its prerequisite failed.
- One warning line reports when ensure falls back to a provider's `HEAD` version.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `ensure-materialize-image` — Settle image providers before `docker build`, fall back to `HEAD` versions after a clean provider failure, recompute floors from usable units, cap recorded overlay-atom versions in the union, and report the fallback.
- `update-apply` — bun-bin's gate precedes the image; node-gyp and qlot failures no longer fail image waiters; waiters blocked by a dirty provider get their own hard-fail.
- `disk-space-preflight` — The image's prerequisites are each provider's work up to settling, not only its file work.
- `run-metrics` — The materialize image counter can record `failed`.

## Impact

`Update.Apply` (`runAdmitPool` gate-key settling and the ensure-failure path), `Update.Spine` (ensure floors and provider floor readers), `Update.Materialize.Ensure` and `Update.Materialize.Floors` (union cap), disk-admission edges, scheduler tests in `test/Test/Apply.hs`, floor tests and README. Image waiters now also wait for bun-bin's gate when bun-bin needs work. Successful provider runs keep their current ordering and timing otherwise. Held entries, the smoke gate and the `image.json` schema are unchanged.

## Non-goals

- Fixing nodejs 26.13.1-r1 in prefix (handoff 4.6) or waiving node-gyp's plain prefix lane.
- Overlay ebuild defects (handoff 4.1, 4.2, 4.5).
- Runtime-lane rules.
- Removing the image's wait on successful providers (the latency cost). That is a separate follow-up.
- Split or per-ecosystem images.
- A new outcome kind, hold retries and new CLI options.
- Changes to the overlay wait-edge between bun-bin and its Bun consumers.
