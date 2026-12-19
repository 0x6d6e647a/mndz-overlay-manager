# Design

## Context

See [the proposal](proposal.md) for the observed cost. `Smoke.CompileCache` already inspects both volumes, measures apparent bytes and reads available and total capacity. Its planner counts both volumes but changes only selected types. The eviction list currently ignores selection. Preparation writes `.last-used` for every planned package and run setup writes it again. A held unit can therefore look like a build.

`Smoke.Run.withSmokeSession` prepares images before cache cleanup. `app/Main.hs` supplies planned runs for standalone smoke and receives the full set of packages needing work from `Update.Spine` for the shared gate. Multiple lanes, re-gates and other commands can reach the same package. See the [cache](specs/smoke-compile-cache/spec.md) and [metrics](specs/run-metrics/spec.md) contracts.

## Goals / Non-Goals

**Goals**

- Use one inspection and one cleanup decision for eviction, messages and recorded evidence.
- Separate protection while waiting, real use and actual advice delivery. Keep behavior independent of progress and metrics settings.
- Preserve package isolation, existing setup scheduling and the per-type package lock.

**Non-Goals**

- No new scheduler, background collector, volume layout migration or extra inspection during builds.
- No changes to gate eligibility, image preflight ordering, package targets or update techniques.

## Decisions

### One snapshot for both budgets (Q1–Q3, Q9, Q11)

Represent the setting in `Config.Types` as automatic or explicit bytes. Parse the quoted `auto` value alongside the existing `parseByteSizeFor` syntax. Thread the setting through the smoke environment and preparation. Keep `CacheOn` carrying the effective byte budget so both compiler limits use the same input.

Calculate both modes in the pure planner from one time and inspection. Use integer arithmetic in bytes. Let C be live apparent bytes before removals, F available bytes, T filesystem capacity and D raw demand. Count each inventory package and type once in D if last used within 14 days, excluding requested resets. Use the live size or its evicted size. Include unselected types. Use last use for demand and removal time for the re-creation window.

```text
ceiling(R) = max(0, C + F - R)
reserve    = max(24 GiB, ceil(T / 10))
target     = ceil(11 * D / 10)
auto       = min(ceiling(reserve), max(floor(T / 2), target))
explicit   = min(ceiling(2 GiB), configured bytes)
```

The half-filesystem baseline supports cold starts. Remembering removed bytes prevents repeated eviction from shrinking the demand estimate. A size cap on auto would change existing overrides. Compare the configured bytes directly with auto, even when the explicit ceiling binds. Warn once at each successful cleanup if strictly greater. Include the effective size when reduced. The warning has no cooldown.

For deterministic attribution, prefer the half-filesystem bound when baseline and target tie and report free space when it lowers the chosen value. Use inclusive 7- and 14-day windows. Preserve the existing 24-hour and 30-day comparisons.

### Cleanup and preparation (Q4–Q6)

Keep inspect, plan and apply under the scheduled cache maintenance lock. After resets, inventory removals and idle expiry, filter out markers, protected entries and unselected volumes before sorting eligible entries by last use. Protect selected types times planned standalone keys or both types times all gate keys. Track the reasons for remaining excess, including bytes in unselected volumes. Keep existing Go and Zig pruning in live selected-type caches.

Use a separate short-lived preparation timestamp (for example `.prepared`) for the existing 24-hour protection between preparation and start. Honor it during concurrent age and budget cleanup, including for a newly created directory with no use stamp. Ignore it for measuring demand and age of last use. Allow stale preparation stamps to expire. Continue to prioritize explicit resets and inventory removal.

Budget eviction removes cache contents and retains the root-owned package directory, `.last-used` and a small `.removed` record containing eviction time and size. Publish complete metadata by atomic replacement. Accept old entries with no marker. Validate the marker fields and propagate genuine helper failures through the existing cache-off path, preserving cancellation. Markers contribute zero live bytes and cannot be evicted twice. Delete the whole entry on reset, inventory removal or expiry. A host-only history file would survive manual volume deletion and could misidentify a fresh volume.

Log one removal summary after successful application, distinguishing reasons and counting only real cache removals. Report budget-specific bytes and youngest age separately from other reasons. Keep the excess warning independent. Use explicit binary units for cache messages. The existing `formatBytesHuman` truncates tenths and emits compact suffixes such as `G`, so keep any display adaptation local and render config literals with `GiB`.

### First real use (Q8)

Preparation ensures writable subdirectories for both layouts and leaves the marker in place. While `withPackageCache` holds the package/type lock, have the existing root setup for that run check the marker at the point of use, record the real last-use time and consume the marker exactly once. Preserve the original last use for inspection until the transition. Return a machine-readable indication of recent removal from setup to the caller before building. Count it atomically in command state and carry it into the run report even on a subsequent build failure. No setup means no consumption.

A prepared list alone would count held units and let overlapping commands claim the same eviction. Read the actual marker under the package lock. Keep helper observations consistent across the transition by storing original last use in the marker as well and reading a complete marker snapshot when present. Protect the newly live entry with its real use stamp before dropping the marker. Never hold the global maintenance lock for a build.

### Advice at completion (Q7, Q9–Q10)

Carry the successful cleanup snapshot and a thread-safe count in the command's smoke environment. Sum only budget removals last used within seven days for the 1 GiB signal. Evaluate eligibility using raw D and either that signal or actual recent re-creations. Do this independently of metrics collection.

Prefer `"auto"` if auto reaches target before rounding. Otherwise round target up to 4 GiB and cap it at the automatic ceiling rounded down to 4 GiB. Offer this numeric size only if larger than the effective budget. Otherwise give free-space guidance. If the recommendation is automatic, use the computed automatic bytes for comparing successive suggestions. A free-space-only warning has no suggested bytes. Apply the early repeat exception only between two numeric comparison values with at least a 25% increase.

After `summaryLines` and before a failure exit for smoke, or on return from `withGateSession` for update, use the existing logger. Preserve ordinary failure summaries. Check update shutdown via `pressCount` and propagate asynchronous exceptions. Avoid logging from unconditional teardown. The gate prerequisite check alone cannot detect operator interruption.

For eligible advice, reacquire `compile-cache.lock` briefly without a job slot, recheck interruption and read the delivery stamp at `<smoke cache>/compile-cache-advice`. Serialize the cooldown check, log dispatch and atomic replacement of the delivery time and optional suggested bytes. This prevents concurrent duplicate advice and leaves interrupted, undelivered advice eligible. Stamp failures are diagnostic only and must not change build results. Preparation-time stamping could suppress advice that nobody saw.

### Metrics and operator output (Q5, Q8, Q10)

Preserve existing event fields, native and `prefix:` labels and schema version. Extend `recordCleanup` with the budget inputs, bound, automatic comparison, demand, potential numeric suggestion and removal details from the planner. Use `size`, `half-filesystem`, `recent-use` or `free-space` for the bound. Each detail has `cache`, `reason`, `bytes`, `last_used_age_s`. Use null for unknown ages. Document `recreated` on cleanup as selected recent markers only. Report actual counts and `logged`, `repeated` or `not-due` separately at completion in `compile-cache.advice`.

Pass recording state into the run report script. Only when recording, measure apparent bytes with `du -sb` on the mounted package cache and emit a tagged counter before the first Rust statistics section. Keep missing measurements distinct from zero. With recording disabled, retain run counters for logging and normal startup inspection. No extra Docker invocation is needed. Keep progress buffering and stdout unchanged.

## Risks / Trade-offs

- [Apparent bytes differ from physical space] → Describe the reserve as a cleanup target. Compression, protected entries and later growth prevent a guarantee. Image checks still precede cleanup.
- [Small filesystems can yield a zero budget] → Floor arithmetic at zero and test the existing minimum positive compiler size encodings. In particular, ccache interprets a literal zero as unlimited.
- [Repeated override warnings] → Emit once per enabled command, independent of advice. Include the automatic comparison so operators can judge the trade-off.
- [Commands overlap or stop mid-run] → Exercise marker claims, stamp serialization and interrupted setup and completion with controlled clocks and fake runners.

## Migration Plan

Existing caches need no conversion. Missing history accumulates naturally after the first budget evictions. Document the new default and explicit `"24GiB"` fallback. Before reverting to an older binary, replace any literal `"auto"` with an explicit size or omit the key. Older binaries ignore the new metadata, so avoid mixing versions while relying on eviction history. No volume reset is required.
