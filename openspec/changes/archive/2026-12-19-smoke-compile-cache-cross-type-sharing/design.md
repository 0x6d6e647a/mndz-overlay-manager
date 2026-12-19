# Design

## Context

See `proposal.md` for the motivation and `specs/` for the required behavior. This section covers only the current state that shapes the approach.

- **Two volumes, per-type entries.** `compileCacheVolumeFor` picks `mndz-smoke-compile-cache` or `mndz-smoke-prefix-compile-cache`. A run mounts `<category>/<package>` of its type's volume at `/var/cache/mndz-compile` (`compileCacheMount`, Docker `volume-subpath`). The planner keys entries by `(SmokeType, package)` (`Smoke/CompileCache/Plan.hs`, `CacheKey`). The cleanup helper mounts both volumes (`helperArgs`), and its inspect and apply scripts loop over types. `cacheStartScript` stamps `.last-used` and consumes `.removed` in the run's own mount root.
- **Owners.** Native builds write as `portage` (uid/gid 250). Prefix builds write as the prefix owner, which has the operator's uid (`checkUidFor`: the operator's uid, or 1000 for root). sccache writes entries with mode 0600, and the cache directories are group-restricted, so neither type can read the other's results.
- **Prefix steps** run as the owner inside a child user namespace (`prefixOwnerArgv`: `unshare --user --map-current-user`). Every smoke container has `SYS_ADMIN`.
- **Docker 29.9's `--mount` has no idmap option**, so any idmapping has to happen inside the container.
- **Runs of one package already run one after another within a command.** `smoke` groups runs per package, native first; the update gate's `runUnitGate` iterates types sequentially. Locks are per type (`packageCacheLockPath`), and cleanup never consults them.
- **The Go eclass resets cgo flags.** `go-env_set_compile_environment` (`go-env.eclass`) exports `CGO_CPPFLAGS=${CPPFLAGS}` from the unpack and configure phases (`go-module.eclass`), after the bashrc's pre-phase hooks run.
- **Prefix `make.conf` has two fragments.** The bootstrap writes `0100_bootstrap_prefix_make.conf` with `CFLAGS="${CFLAGS} -O2 -pipe"`, which duplicates the amd64 profile's flags. Prefix runs write their own fragment, `9000-mndz-smoke.conf` (`prefixSetupScript`), which Portage reads later.
- **Evidence.** The 2026-12-18 spikes proved the idmapped mount (hits, stores and evictions in both directions, including through the prefix's child namespace), measured reuse, and showed the cgo collision and the marker that separates it. The independent review in the wiki (`computing/projects/mndz-overlay-manager/reports/smoke-shared-compile-cache-layout-second-opinion.pdf`) tested nested `volume-subpath` mounts with the idmapped binds in both images.

## Goals / Non-Goals

**Goals:**

- A package's Go and Rust results serve both smoke types, with no copying and no change to who builds.
- Exactly one cache entry per package for the budget, with one lock covering runs of both types and cleanup's destructive steps.
- Cross-type reuse never covers results that legitimately differ by type: cgo outputs, configure results and ccache.
- No new container privileges, and no regression where idmapped mounts are unavailable.

**Non-Goals:**

- Patching sccache, changing `portage`'s uid, reflink copies, or overlayfs. These were all evaluated and rejected; see Decision 1.
- Sharing ccache, configure or Zig results, or adding a third smoke type.
- Changing the 4 GiB per-package Rust limit before measuring.
- Migrating old cache contents or deleting the old prefix volume from the program.

## Decisions

### 1. Share through an idmapped bind mount made inside the prefix container

Root in the prefix run's setup binds the shared directories with `X-mount.idmap='b:250:<owner>:1 b:0:0:1'`. On-disk `portage` files appear as the owner's, the owner's writes land on disk as 250, and root stays root. Native runs mount the shared directories directly.

The prefix image's `$EPREFIX/bin/mount` (util-linux 2.42.3) is setuid to the owner and refuses idmapped mounts for root, and CentOS's own `mount` (2.23) lacks the option. Setup therefore copies `$EPREFIX/bin/mount` to a root-only, non-setuid path before any package code runs and uses that copy.

Numeric ids are used everywhere: the prefix image has no `portage` group name. If the owner's uid is 250, the mapping is the identity and a plain bind is used.

*Alternatives:*
- **Reflink copies before each run.** Cheap on btrfs but a full copy elsewhere, and results cross over only at the next run.
- **Patched sccache with a shared group and ACLs.** Carries a patch, and cross-type hits can never refresh timestamps.
- **Making `portage` the operator's uid.** Changes how native builds run.
- **overlayfs over native's directory.** Copies an entry into the upper layer on every timestamp change. Its deletions only add whiteouts, which free nothing and hide the entry for good. It still needs the idmap, and it works in one direction only.

### 2. One volume, one entry per package, with `meta/` for cleanup's records

```
mndz-smoke-compile-cache/
  .layout                                   layout version, root only
  <category>/<package>/                     root:root 0755, one cache entry
    meta/    .last-used [.removed] [.prepared]   root only
    shared/  go/ sccache/                   root:250 2775 dirs; files 250 on disk
    native/  ccache/ autoconf/ zig/ go/ sccache/       root:250 2775; go/ sccache/ are empty mount targets
    prefix/  ccache/ autoconf/ zig/ go/ sccache/       owner:owner 2775; go/ sccache/ are mount targets, or private results in fallback
```

Run mounts use nested Docker `volume-subpath` mounts:

| Run | `/var/cache/mndz-compile` | `…/go`, `…/sccache` | Other |
|---|---|---|---|
| native | `<pkg>/native` | `<pkg>/shared/go`, `<pkg>/shared/sccache` | `<pkg>/meta` at a root-only path |
| prefix | `<pkg>/prefix` | idmapped binds from a staging mount of `<pkg>/shared`, made by setup | `<pkg>/meta` at a root-only path |

- **Paths stay the same.** Inside the container the cache paths don't change, so the bashrc hooks, the ccache configuration and the Go entry count stay as they are.
- **`meta/`.** `cacheStartScript` reads and writes `meta/` instead of the mount root. No build ever sees cleanup's records, the other type's private part, or another package.
- **Staging mount.** After binding, the staging mount is unmounted.

The planner's `CacheKey` becomes the package key. `CacheEntry` loses `ceType`, and `ciTypes` no longer partitions entries: the "unselected volume" carve-out and its warning reason go away. Protection becomes "the package has planned runs", and labels become `category/package`. Inspection measures the whole package directory, fallback files included, and reads stamps from `meta/`.

*Alternatives:*
- **A third volume for the shared parts.** Separate lifetimes for under 1% of the bytes, and one volume more.
- **Native's directory serving both types.** Attributes prefix use to native.
- **A nested `shared/` entry.** Every cleanup step would need special cases.

The review also proposed **one volume with sibling entries**, where `shared/`, `native/` and `prefix/` each have their own stamps. That remains a later option without moving any files, if per-type data grows.

### 3. One lock per package; cleanup takes it for destructive steps

Runs of both types take `compile-cache.d/<category>/<package>.lock`. The prefix lock directory is retired, and the waiting message drops the type word.

Under the maintenance lock, cleanup *tries* the package lock (non-blocking) before a reset or an inventory removal:
- **Busy inventory removal:** skipped until a later cleanup.
- **Busy reset:**
  1. Release the maintenance lock, and leave `runCacheMaintenance` so the update scheduler's job slot is not held.
  2. Log the waiting message and block on the package lock.
  3. Take the maintenance lock again while still holding the package lock, then inspect again and plan again.

This ordering cannot deadlock. Runs only ever block on a package lock. Cleanup holding the maintenance lock never blocks on a package lock. A waiting reset blocks on the maintenance lock only while holding the one package lock it needs.

Budget and idle eviction need no lock: a running package was stamped at start, and preparation is protected for 24 hours.

A reset can still remove a prepared package between another command's preparation and its container creation. To handle that, a run whose `docker create` fails on a missing `volume-subpath` recreates that package's directories with the helper, while holding its package lock, and retries once.

### 4. Fallback is decided per command by the first prefix run

The first cache-enabled prefix run's setup attempts the binds before the Go baseline count and before `cacheStartScript`. Setup prints whether sharing succeeded and the error if it failed. On failure, setup unmounts anything partly mounted and continues: `prefix/go` and `prefix/sccache` are then the run's private stores.

The command records the outcome in its cache state, logs the warning once, and later prefix runs skip the attempt. Each run reports `shared` for metrics.

Cleanup prunes fallback files unused for 30 days:
- Go and Zig, by the existing modification-time rule, applied to `shared/go`, `prefix/go`, `native/zig` and `prefix/zig`;
- private sccache files, by the same rule on `prefix/sccache`.

The shared sccache store keeps relying on sccache's own size limit and on package expiry.

A separate probe container was rejected. The first run's own setup tests the real volume, ids and image at no extra cost.

### 5. The cgo marker and the prefix flags live in the prefix's `make.conf` fragment

`9000-mndz-smoke.conf` gains these lines, with and without the cache:
- `CFLAGS="-O2 -pipe"` and `CXXFLAGS="${CFLAGS}"`;
- `CPPFLAGS="${CPPFLAGS} -DMNDZ_SMOKE_PREFIX=1"`;
- `CGO_CPPFLAGS="${CGO_CPPFLAGS} -DMNDZ_SMOKE_PREFIX=1"`.

Every eclass path derives `CGO_CPPFLAGS` from `CPPFLAGS`, including `go-env_run`. The direct `CGO_CPPFLAGS` covers Go builds outside the eclass.

Go then gives cgo actions different keys in the two types. Their dependents follow automatically, because Go hashes dependencies' output content. ccache's preprocessor mode ignores a define that changes no preprocessed output, so the marker costs C compiles nothing. Normalizing `CFLAGS` costs one round of prefix misses, which the empty start absorbs.

*Alternatives:*
- **Re-appending the marker in our pre-phase hooks.** Misses ebuilds that rerun the eclass setup inside a phase.
- **Keeping Go private.** Gives up about 86% of dolt's reuse.

### 6. Layout version and the empty start

Before inspection, the helper checks `.layout`:
- **Missing, with package directories present:** the earlier layout. The helper deletes the volume's contents, writes the current version and reports the conversion. The command logs one line that the compile cache was emptied for a new layout and that `mndz-smoke-prefix-compile-cache` is unused and can be removed with `docker volume rm`.
- **Missing, volume empty:** write the version.
- **Unknown version:** fail with a distinct status, so the command warns and runs without the cache, leaving the volume unchanged.

Commands with `--no-compile-cache` never convert. Their resets delete `<category>/<package>`, which is the whole package in either layout.

### 7. Resets clear the whole package

A reset removes `<category>/<package>` whatever `--type` selects. When fewer than all types are selected, the removal summary says that both types' caches were reset. History clears with the entry.

### 8. Metrics and limits

- **Metrics.** The `compile-cache` event adds `shared`. Cleanup labels drop the `prefix:` form.
- **Limits.** The per-package limits stay as they are: sccache `min(4 GiB, budget)` for the one shared store, and ccache `min(1 GiB, budget)` for each type's part. mise's shared hit rate is measured after landing (tasks).

## Risks / Trade-offs

- **Idmapped mounts unavailable** (kernel, filesystem under `/var/lib/docker`, rootless Docker) → the prefix falls back to private results, as before the change, and warns once.
- **A Go build that resets `CGO_CPPFLAGS` itself** could share cgo results across types. Those results would hide prefix header problems rather than break builds → the acceptance test checks the marker in a real dolt build, and `CGO_CPPFLAGS` is set as well as `CPPFLAGS`.
- **Hardcoded prefix `CFLAGS`** could drift from the profile → the prefix image's profile is pinned with its bootstrap, a test checks the compile line, and the upstream bug draft could make the override unnecessary.
- **One 4 GiB Rust store per package** instead of two: mise's union of both types' old results is 5.52 GiB, including old versions → keys overlap by about 96%, so the working set stays close to one type's. Measure, then adjust in a follow-up if second-cycle misses rise.
- **Package-granular eviction** removes both types' small private parts together, and a single-type command may evict a package the other type used → private parts are under 1% of bytes. The behavior is specified.
- **An older build run against a converted volume** would misread it and could delete it → README warning; the old prefix volume stays until the final manual task, so rolling back stays possible.
- **A waiting reset can wait as long as another command's build** → it logs that it is waiting, it can be interrupted, and other commands' cleanups and runs are not blocked.
- **sccache replays cached warnings** that contain the other type's build paths → cosmetic only.

## Migration Plan

1. The first cache-enabled command after upgrading converts `mndz-smoke-compile-cache` (empties it) and logs that `mndz-smoke-prefix-compile-cache` is unused.
2. Expect a cold wave: every package rebuilds its caches once, roughly a day of extra update time.
3. Run the acceptance checks in `tasks.md` on real packages.
4. Final manual step: `docker volume rm mndz-smoke-prefix-compile-cache`.

Rollback before step 4: stop using the new build, remove `mndz-smoke-compile-cache` and run the older build. It recreates the native volume cold and finds its old prefix volume intact.

## Acceptance results, 2026-12-18 to 2026-12-19

The first cache-enabled release run passed for `dev-lang/deno-bin`. The read-only volume check confirmed layout 2, root ownership and mode 0600 on `.layout`, root:root 0755 on the package and `meta/`, root:250 2775 on `native/` and `shared/`, and 1000:1000 2775 on `prefix/`. All store subdirectories matched their parent. The default log level hid the original conversion notice. The helper's 38 output bytes matched the conversion marker and recorded filesystem line. After changing the notice to warning level, two preparations of an isolated legacy fixture printed the notice exactly once.

The operator ran five dev-build smoke commands on amd64. All 20 runs passed with `shared=true`. Each command recorded one cleanup and a 50 GiB budget, so the shared sccache limit was 4 GiB per package.

### Go reuse

For `dev-db/dolt-2.8.5`, the prefix build in each lane compiled exactly the five packages that invoked cgo. The five cgo invocations and all 77 C/C++ compile commands in each prefix build carried `-DMNDZ_SMOKE_PREFIX=1`. Neither native log contained the marker. The number of new Go cache entries includes multiple actions per package.

| Lane | Native Go packages compiled | Prefix Go packages compiled | Native entries added | Prefix entries added |
|---|---:|---:|---:|---:|
| amd64 | 1,273 | 5 | 4,431 | 626 |
| ~amd64 | 1,274 | 5 | 4,435 | 627 |

### Rust reuse

Each cell gives sccache hits / misses for one run. Each lane ran native first.

| Package | Cycle | amd64 native | amd64 prefix | ~amd64 native | ~amd64 prefix |
|---|---:|---:|---:|---:|---:|
| `usage-7.6.1` | 1 | 0 / 146 | 146 / 0 | 0 / 146 | 146 / 0 |
| `usage-7.6.1` | 2 | 146 / 0 | 146 / 0 | 146 / 0 | 146 / 0 |
| `mise-2026.12.12` | 1 | 0 / 1,122 | 1,121 / 1 | 0 / 1,122 | 1,121 / 1 |
| `mise-2026.12.12` | 2 | 1,121 / 1 | 1,121 / 1 | 1,121 / 1 | 1,121 / 1 |

Keep the 4 GiB limit. The second mise cycle had 4,484 hits and four misses (99.91% hits). Both lanes retained the first cycle's prefix hit rate across all four warm runs. These measurements give no reason to raise the limit.
