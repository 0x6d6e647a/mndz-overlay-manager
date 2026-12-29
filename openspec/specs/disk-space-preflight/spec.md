# disk-space-preflight Specification

## Purpose

Estimate and gate free disk space for `update` heavy writes on the effective temp root and manager distfiles path so concurrent materialize and manifest fetches fail early with actionable messages instead of mid-write ENOSPC.

## Requirements

### Requirement: Resolve free-space check roots

The program SHALL resolve at least these paths for free-space evaluation during `update`:

1. **Effective temp root** — the directory used as the filesystem root for free-space measurement for temporary work (environment `TMPDIR` when set and usable; otherwise the process default temporary directory, typically `/tmp`). Product temporary workspace trees defined by `temp-workspace` SHALL reside under this root; free-space evaluation SHALL measure this root’s filesystem (not a separate device solely because of the `mndz/overlay-manager/<run-id>` subdirectory).
2. **Effective manager distfiles path** — as defined by `manager-distfiles` (CLI, config, or XDG default).

The program SHALL NOT query or measure the host Portage `DISTDIR` for the disk-space gate.

Free-space measurements SHALL use the free bytes available on the filesystem that backs each resolved path.

#### Scenario: TMPDIR overrides temp root

- **WHEN** `TMPDIR` is set to a usable directory on a distinct filesystem from `/tmp`
- **THEN** temp free-space evaluation uses that directory’s filesystem

#### Scenario: Manager distfiles path is always evaluated

- **WHEN** `update` runs a disk-space feasibility gate
- **THEN** free space on the effective manager distfiles path is included in hard feasibility checks

#### Scenario: Workspace subdirectory does not change the measured filesystem

- **WHEN** product temporary work will write under `<temp-root>/mndz/overlay-manager/<run-id>/` on the same filesystem as the effective temp root
- **THEN** the disk-space gate’s temp free-space check still uses the effective temp root’s filesystem free bytes

#### Scenario: Host Portage DISTDIR not measured

- **WHEN** `update` runs the disk-space feasibility gate on a host whose Portage `DISTDIR` filesystem is nearly full
- **THEN** the gate neither warns nor fails because of that filesystem

### Requirement: Disk gate units are needs-work heavy units only

The command-level disk-space feasibility gate for `update` SHALL include estimated need only for packages that **need work** under the same rules used to decide apply soft-skip vs apply (outdated GitMv; runtime-lane gaps or content/Manifest fixes for `DepsAndAssets`), and only for units that may perform **heavy** temporary materialize and/or manager distfiles fetches that require additional free space. Packages that soft-skip as up to date or already matching plan SHALL NOT contribute unit needs. Packages that hard-fail during plan or reuse/full classification (probe/API failure) SHALL NOT contribute unit needs. Work that needs only prune or overlay content edits with no heavy temp materialize and no planned missing distfile fetch SHALL NOT contribute unit needs.

#### Scenario: Bare update ignores up-to-date heavy packages

- **WHEN** the user runs `update` with no package arguments, the inventory contains multiple `DepsAndAssets` packages that do not need work, and exactly one package needs heavy full-path or reuse work
- **THEN** free-space feasibility uses only the unit need(s) for the package that needs work, not full-path estimates for the up-to-date packages

#### Scenario: Plan hard-fail excluded from gate

- **WHEN** a package needs work but reuse/full classification fails with a probe or API error for that package
- **THEN** that package does not contribute to max or concurrent-sum needs and other packages’ units are still evaluated

#### Scenario: Prune-only needs no heavy unit

- **WHEN** a `DepsAndAssets` package needs work solely for exact-set prune with no materialize and no missing distfile fetch
- **THEN** the disk-space gate does not hard-fail solely because free space would be insufficient for a hypothetical full materialize of that package

### Requirement: Reuse versus full classification for gate estimates

Before computing disk-space unit needs for a `DepsAndAssets` package that needs work and may publish or fetch assets, `update` SHALL classify each planned heavy PV unit as **reuse**, **full path**, or package hard-failure using a GitHub release asset probe after assets token and assets-path requirements for that run have been satisfied when any such package needs work. The classification SHALL use every required primary and companion basename and the plan's forced-full status.

Classification SHALL follow:

1. Complete required release asset set present and PV not forced full -> **reuse**. Its baseline SHALL sum one size per required basename: positive GitHub asset size when available, otherwise the exact matching Manifest `DIST` size, otherwise the reuse ecosystem floor for that unresolved basename. Apply reuse expansion and the fixed safety margin to that complete-set baseline.
2. No release tag -> **full path**; baseline from Manifest or ecosystem full-path floor and full-path expansion factors.
3. Existing partial release, or existing complete release for a forced-full PV -> **hard-fail that package** because full publication cannot mutate an existing tag; exclude it from gate units.
4. Transport, HTTP API, or parse failure for the probe -> **hard-fail that package** (not the whole command solely for that package); exclude it from gate units.
5. Unusable or missing token when assets work requires a token at hard-require time -> **spine hard-fail** before classification of assets units.

Absence of a release tag SHALL NOT be a package hard-fail; it SHALL select the full-path class. Presence of only a subset of required assets SHALL NOT be treated as release absence or reuse.

#### Scenario: Existing asset uses reuse estimate

- **WHEN** a needs-work unit is not forced full and every required release asset is present with usable sizes
- **THEN** the unit's temp need is derived from the sum of every required asset size as a reuse estimate, not a full-path ecosystem expansion

#### Scenario: Missing asset uses full path estimate

- **WHEN** a needs-work unit has no target release tag or matching asset because the release is absent
- **THEN** the unit is estimated as full-path materialize for free-space feasibility

#### Scenario: Missing companion size uses exact Manifest fallback

- **WHEN** a reusable multi-asset release has a positive primary API size but no usable companion API size and Manifest has an exact positive companion `DIST` size
- **THEN** the reuse baseline includes both the primary API size and the companion Manifest size

#### Scenario: Forced-full complete release hard-fails package

- **WHEN** every required asset exists but the planned PV is forced full
- **THEN** classification hard-fails that package and excludes it from disk-gate units rather than using a reuse estimate

#### Scenario: Partial release hard-fails package

- **WHEN** the target release exists with only a subset of required primary and companion assets
- **THEN** classification hard-fails that package and excludes it from disk-gate units rather than estimating a full path that cannot publish

#### Scenario: Probe error hard-fails package not whole inventory gate math

- **WHEN** the release probe fails with a network or API error for one needs-work package and other packages classify successfully
- **THEN** the failing package is hard-failed and excluded from unit needs while the gate still evaluates the successful packages' units

### Requirement: Multi-PV sequential need is max single PV

When multiple planned PVs of the same package require heavy work and those PVs materialize sequentially within the package job, the package SHALL contribute to concurrent-sum calculations using the **largest** single-PV need on that filesystem among those PVs, not the sum of all of that package’s PV needs.

#### Scenario: Three sequential full PVs count as largest

- **WHEN** one package has three sequential full-path PV units with temp needs 1 GiB, 2 GiB, and 3 GiB and no other packages need work
- **THEN** concurrent sum on temp under any `--jobs` is 3 GiB for that package’s contribution, not 6 GiB

### Requirement: Per-unit write need estimation

For each planned `update` **heavy** unit that may perform heavy disk writes (from packages that need work, after reuse vs full classification when applicable), the program SHALL compute an estimated need in bytes per relevant filesystem using the following order:

1. **Exact or near-exact size** when the unit is classified **reuse**: use GitHub release asset `size` when available, with a small expansion factor not exceeding about ten percent growth, then apply the fixed safety margin separately; when size is missing, use Manifest same-class `DIST` size or the reuse ecosystem floor as baseline under reuse rules.
2. **Baseline compressed size** for **full-path** materialize or planned distfile fetch: prefer the size field from the overlay package Manifest `DIST` line for the latest related distfile of the same asset class (vendor, deps, crates, or upstream archive); otherwise use a prior or matching GitHub release asset `size` when available.
3. **Ecosystem floor** when no baseline exists: a documented minimum reservation by ecosystem or technique class (Go full materialize, Cargo, npm/Bun, Sbcl, GitMv fetch, reuse-without-size).

Full-path materialize estimates SHALL multiply baseline compressed size by an **ecosystem expansion factor** (named product constants) to approximate peak work-tree plus simultaneous output tarball usage on the temp filesystem. Estimated need for a filesystem check SHALL then add a fixed safety margin of **256 MiB**.

The program SHALL NOT invent full-path unit estimates for packages that do not need work solely because they appear in the selected inventory.

#### Scenario: Manifest baseline for full Go path

- **WHEN** a unit will full-path materialize a Go vendor asset and the package Manifest has a `DIST` line for a prior `*-vendor.tar.xz` with a positive size
- **THEN** the temp need estimate is derived from that size times the Go expansion factor plus the 256 MiB margin

#### Scenario: Reuse uses GitHub asset size

- **WHEN** a unit will reuse an existing release asset and the release metadata includes asset `size`
- **THEN** the temp need estimate is based on that size (near-exact) plus the 256 MiB margin, not on full materialize expansion factors

#### Scenario: Missing baseline uses ecosystem floor

- **WHEN** no Manifest DIST size and no GitHub asset size are available for a full-path unit
- **THEN** the need estimate uses the ecosystem floor plus the 256 MiB margin

#### Scenario: Up-to-date package not estimated as full path

- **WHEN** a `DepsAndAssets` package is selected in inventory but does not need work
- **THEN** the disk-space gate does not include a full-path materialize need for that package

### Requirement: Opencode's estimate covers its unpacked packages

The full-path temp estimate of `dev-util/opencode` SHALL use an expansion factor and a floor of its own, which cover its clone, its unpacked packages for both architectures, the program that the arm64 build check writes, and the finished archive. Other npm and Bun packages SHALL keep their factor and floor.

#### Scenario: Baseline from the Manifest

- **WHEN** opencode needs a full-path build and its Manifest records a deps archive of 376,274,560 bytes
- **THEN** the temp estimate is at least 3,200,000,000 bytes

#### Scenario: No baseline

- **WHEN** opencode needs a full-path build and no earlier archive size is known
- **THEN** the temp estimate is at least 3,200,000,000 bytes

#### Scenario: Another Bun package

- **WHEN** `dev-util/ralph-tui` needs a full-path build
- **THEN** its temp estimate uses the factor for npm and Bun packages

### Requirement: Already-present distfiles need no DISTDIR reservation

When estimating manager distfiles need for a planned fetch, a distfile basename that already exists under the effective manager distfiles path SHALL contribute **zero** additional bytes to that unit’s DISTDIR need for the gate (the file need not be re-downloaded).

#### Scenario: Cached vendor tarball

- **WHEN** the planned unit would fetch `pkg-1.0-vendor.tar.xz` into manager distfiles and that file already exists there
- **THEN** the manager distfiles need for that file is treated as zero for the feasibility gate

### Requirement: Concurrent feasibility under package jobs

Given the effective package job limit `N` (`--jobs`), the program SHALL compute, per filesystem (after merging same-device roots):

- **max need** — the largest single-unit need on that filesystem among planned heavy units
- **concurrent sum** — the sum of the up to `N` largest unit needs on that filesystem (units that may hold write reservations concurrently under the package job limit)

Within a single package, multi-PV full materialize that is sequential SHALL NOT count two of that package’s PVs as concurrent with each other for the concurrent sum. Distinct packages (or units that may run under different package jobs) MAY contribute concurrently up to `N`.

#### Scenario: Jobs one means concurrent sum equals max

- **WHEN** `--jobs` is `1` and multiple packages have temp needs
- **THEN** concurrent sum on temp equals the single largest unit temp need

#### Scenario: Jobs two sums two largest

- **WHEN** `--jobs` is `2` and three packages have temp needs 1 GiB, 2 GiB, and 3 GiB
- **THEN** concurrent sum on temp is 5 GiB (2 GiB + 3 GiB)

### Requirement: Same-device paths share one budget

When two hard-check paths (effective temp root and effective manager distfiles path) resolve to the same filesystem device, the program SHALL treat them as **one** free-space budget: free bytes measured once, and needs that would write to either path on that device SHALL be combined for max and concurrent-sum calculations for that device.

#### Scenario: TMPDIR under home with XDG distfiles on home

- **WHEN** temp root and manager distfiles both reside on the same device
- **THEN** the gate compares free space on that device against combined needs rather than requiring each path’s free space independently to cover only its own needs while double-counting free

### Requirement: Command-level hard fail when free space is insufficient

Before concurrent package mutation that can open heavy temp trees or perform planned distfiles fetches, `update` SHALL measure free space on each hard-check filesystem (or merged device) and **hard-fail the command** (log error, exit status `1`, no further package mutation) when either:

1. free bytes &lt; max need + applicable accounting already including the 256 MiB margin in needs, or equivalently free is less than the largest unit’s required bytes; or
2. free bytes &lt; concurrent sum for that filesystem under the effective `--jobs`.

The error message SHALL name the path or filesystem role (temp root and/or manager distfiles), report free space and required space in human-readable form, and include remediation hints that mention setting `TMPDIR` to roomier storage, freeing space, and/or lowering `--jobs`.

#### Scenario: Free below largest unit need

- **WHEN** the largest planned full-path unit requires more free temp space than is available even alone
- **THEN** `update` logs an error naming the temp root and exits with status `1` before package mutation

#### Scenario: Free above max but below concurrent sum

- **WHEN** free temp space can fit the largest unit alone but not the concurrent sum under the effective `--jobs`
- **THEN** `update` hard-fails the command with a message that indicates concurrent demand and mentions lowering `--jobs` as a remediation

### Requirement: Full-path admit recheck

When a unit begins full-path materialize (or another heavy temp write phase gated by this capability), the program SHALL re-measure free space on the temp filesystem and hard-fail **that unit** (not necessarily the whole command) if free space is less than that unit’s temp need, so external disk consumption after the command gate is still caught.

#### Scenario: Free space shrinks after command gate

- **WHEN** the command gate passed and later, at full-path admit for a unit, temp free space is below that unit’s need
- **THEN** that unit hard-fails with a free-space error and other packages may continue per `update-command` hard-fail aggregation rules

### Requirement: Post-clone remeasure when useful

After a shallow clone (or equivalent early tree materialization) on the full path, the program SHALL attempt to measure the work tree size when a cheap directory-size measurement is available. When a measurement is obtained, the program SHALL hard-fail the unit if measured size plus remaining phase estimate exceeds free temp space for that unit alone. When measurement is unavailable, the program SHALL continue without treating missing measurement as a spine failure (command gate and admit recheck still apply).

#### Scenario: Clone larger than remaining free

- **WHEN** after clone the measured tree plus remaining phase estimate exceeds free temp space for that unit alone
- **THEN** the unit hard-fails before continuing download or pack phases that would likely ENOSPC

### Requirement: GitHub release asset size is available for estimation

When the program parses GitHub release assets for lookup or reuse, it SHALL capture the asset byte `size` from the API payload when present so free-space estimation and reuse reservations can use it.

#### Scenario: Release JSON includes size

- **WHEN** a release asset object includes a numeric `size` field
- **THEN** that size is available to free-space estimation for the matching asset name

### Requirement: Disk gate re-runs for units discovered after overlay re-plan

When `update` re-plans withheld overlay wait-edge consumers after a provider signed commit and that re-plan introduces needs-work heavy units that were not included in the previous disk-space feasibility gate, the program SHALL evaluate the disk-space gate for those **new** units before those units mutate, using the same reuse versus full classification and needs-work-only rules as the initial gate. Insufficient free space at that re-entry SHALL hard-fail the affected consumers (or the command when the gate is command-level for those units) and SHALL NOT roll back already-committed overlay units. Units already gated and admitted SHALL NOT be required to pass a second gate solely because a sibling consumer was re-planned.

#### Scenario: Ralph full-path need gated after bun-bin commit

- **WHEN** the initial gate ran with no ralph-tui heavy units because ralph-tui was a start-of-run skip, bun-bin then committed, and ralph-tui re-plan needs full-path materialize
- **THEN** free-space feasibility is evaluated for that ralph-tui unit before ralph-tui mutate
- **AND** bun-bin’s overlay commit is not reverted if that gate fails

### Requirement: Conservative free space before materialize image build

When `update` will `docker build` a materialize image as specified by `ensure-materialize-image`, the program SHALL evaluate free space on the filesystems that back **image layers** and **BuildKit cache**, discovered from live Docker and (when needed) containerd configuration, and SHALL hard-fail that ensure before starting `docker build` if free bytes are below a conservative bound for the work about to run. Paths that share a filesystem SHALL use one combined bound; distinct filesystems SHALL use role bounds (layers versus cache). The bound MAY distinguish a first full image from adding one toolchain. The program SHALL NOT charge the overlay path used as a read-only bind-mount. The program SHALL NOT require a precise model of Docker layer or BuildKit cache reuse. The program SHALL NOT treat a hardcoded docker data directory as the sole image-storage filesystem. When Docker uses the containerd snapshotter and image layers are not under the Docker data-root, and containerd’s data root cannot be resolved, this gate SHALL hard-fail before `docker build` as specified by `ensure-materialize-image`. When ensure will not `docker build`, this check SHALL NOT fail the run solely for image-build space. This gate is in addition to the existing needs-work unit gate for materialize `work/`/`out/` and manager distfiles.

#### Scenario: No build skips image-build space fail

- **WHEN** the current materialize image already satisfies this prepare
- **THEN** `update` does not hard-fail solely because Docker storage would be insufficient for a full rebuild

#### Scenario: First image build gated

- **WHEN** ensure will `docker build` a first materialize image and the filesystem that backs image layers (and, when distinct, BuildKit cache) is below the conservative bound for that role
- **THEN** ensure hard-fails before `docker build` with a message that names the probed path(s) and free versus need

#### Scenario: Distinct cache and layer volumes are both listed

- **WHEN** ensure will `docker build`, image layers and BuildKit cache are on distinct filesystems, and at least one of those filesystems is below its role bound
- **THEN** the error names both paths, their roles, and free versus need for each

### Requirement: Uv ecosystem floor

When no Manifest `DIST` size and no release-asset size is available, a Uv full-path estimate and a Uv reuse-without-size estimate SHALL use a documented Uv floor. That floor SHALL be a named product constant greater than zero, applied on the same path as the other ecosystem floors, including the fixed 256 MiB safety margin.

#### Scenario: Missing baseline uses the Uv floor

- **WHEN** a Uv full-path unit has no matching Manifest `DIST` size and no release-asset size
- **THEN** the need estimate uses the Uv floor plus the 256 MiB margin

### Requirement: Conservative free space before smoke image build

When `smoke`, or `update` for its gated runs, will `docker build` the smoke image as specified by `smoke-image`, the program SHALL evaluate free space on the filesystems that back image layers and BuildKit cache, discovered the same way as for a materialize image build. When free bytes are below a conservative bound for a base-only image, `smoke` SHALL exit with status `1` before `docker build`, and `update` SHALL act as specified by `update-smoke-gate` for unready gate prerequisites. When the smoke image will not be built, this check SHALL NOT fail the command.

#### Scenario: Build gated

- **WHEN** `smoke` will build its image and the filesystem that backs image layers is below the bound
- **THEN** the command exits with status `1` before `docker build`, naming the probed path and free versus need

#### Scenario: Reused image skips the gate

- **WHEN** the recorded smoke image is reused
- **THEN** `smoke` does not fail solely because Docker storage would be too small for a rebuild

#### Scenario: Update needs a smoke image build on a full disk

- **WHEN** `update` needs the smoke image, it must be built, and the image-layer filesystem is below the bound
- **THEN** no unit is published or committed and `update` exits with status `1` naming the probed path and free versus need

### Requirement: Smoke does not estimate per-run build space

`smoke` and `update` SHALL NOT estimate or reserve free space for the tree snapshot or for builds inside smoke containers. The `update` disk-space feasibility gate SHALL NOT include gated runs. A standalone smoke run that exhausts storage SHALL be reported as a failed run with its log, and the command SHALL continue with the next run. A gated run that exhausts storage SHALL fail its gate as specified by `update-smoke-gate`.

#### Scenario: Build runs out of space

- **WHEN** the package step of a run fails because the container's storage is full
- **THEN** that run is reported as `fail: build` and the next run starts

#### Scenario: Gated run runs out of space

- **WHEN** a gated run's package step fails because container storage is full
- **THEN** that unit's gate fails and other units continue

### Requirement: Device reservations survive slot release

Update SHALL retain the existing top-N preflight using package slots, per-package peak over sequential PVs, and combined same-device demand. During mutation, admission SHALL atomically reserve estimated additional demand on every affected device. Reconcile free space and outstanding demand as files are created, copied, retained and removed. A copy or fetch that has finished SHALL stop counting as outstanding demand, because live free space already reflects its bytes. Yielding an execution slot SHALL NOT release retained staging capacity.

#### Scenario: Retained staging

- **WHEN** a staged package yields its slot and another package would exceed available device capacity
- **THEN** the second package waits without holding an execution slot

#### Scenario: Completed DISTDIR copy is not counted twice during an atom wait

- **WHEN** package A has copied 60 bytes of staged distfiles into the manager distfiles path, free space there has dropped from 140 to 80 bytes, A then waits for an atom provider B, and B needs 50 bytes on that device
- **THEN** B is admitted, because the 60 copied bytes are no longer outstanding demand

#### Scenario: Failed or cancelled copy releases its reservation

- **WHEN** copying a unit's staged distfiles into the manager distfiles path fails part way or the unit is cancelled during the copy
- **THEN** the copy reservation ends, files already written stay visible through live free space, and the unit's retained staging is still counted

#### Scenario: Split devices reconcile the distfiles device

- **WHEN** the temp root and the manager distfiles path are on different devices and another package's demand lands on the distfiles device
- **THEN** a finished copy stops counting on the distfiles device and the temp device's retained staging is unchanged

#### Scenario: A request above live free space still waits

- **WHEN** a request exceeds the live free space on its device after finished copies stop counting
- **THEN** the request waits or fails under the existing disk-limited forward-progress rules

### Requirement: Disk-limited forward progress

When space is constrained, admit known prerequisites first. If no running or eligible work can release sufficient capacity, update SHALL fail affected work, identify the waiting package, prerequisite where applicable, filesystem, retained bytes and additional bytes needed, and continue independent work. It SHALL NOT automatically evict staging.

#### Scenario: Wait for an eligible release

- **WHEN** A needs B and A retains the only staging capacity, but C is publishing and its cleanup will free enough space
- **THEN** B waits for cleanup; if no such release is possible the manager reports the stall instead of waiting indefinitely

### Requirement: Manifest fetch need for DepsAndAssets units

The disk-space gate SHALL include, for each planned `DepsAndAssets` unit, the bytes its `ebuild … manifest` run will fetch into the manager distfiles path other than the unit's own assets. The estimate SHALL use the expanded `SRC_URI` in the md5-cache entry of the newest local PV, mapped to the target PV, with sizes from the package Manifest. A name already present under the path SHALL count as zero.

#### Scenario: Cargo git crates are counted

- **WHEN** a Cargo package's md5-cache `SRC_URI` lists its source tarball and three git-crate tarballs, and the Manifest records their sizes
- **THEN** the unit's manager distfiles need includes all four files and excludes the assets-repository crates tarball

#### Scenario: Names are mapped to the target PV

- **WHEN** the newest local PV is `0.18.1`, the target PV is `0.19.0`, and the listed source tarball is `wordcraft-0.18.1.tar.gz`
- **THEN** the estimate counts `wordcraft-0.19.0.tar.gz` using the recorded size of the old file

#### Scenario: Present distfile counts as zero

- **WHEN** a listed distfile already exists under the manager distfiles path under its mapped name
- **THEN** that file adds zero bytes to the unit's manager distfiles need

#### Scenario: USE-conditional URLs are counted

- **WHEN** a listed URL sits inside a USE-conditional group
- **THEN** its file is counted, because the manifest run fetches it regardless of USE

#### Scenario: Multiple PVs use the largest

- **WHEN** a package materializes several PVs sequentially
- **THEN** its manifest fetch need is the largest single-PV estimate, not the sum

### Requirement: Manifest fetch estimate falls back with a warning

When the md5-cache entry or the Manifest sizes needed for the manifest fetch estimate are unavailable, the estimate SHALL fall back, in order, to the largest non-asset `DIST` size in the Manifest and then to the documented distfile fetch floor. The gate SHALL report which units used a fallback as warnings and SHALL NOT fail solely for that reason.

#### Scenario: New package without a Manifest

- **WHEN** a `DepsAndAssets` package has no local ebuild and no Manifest
- **THEN** its manifest fetch need uses the distfile fetch floor and the gate reports a warning naming that package

#### Scenario: Sizes missing for a listed name

- **WHEN** the md5-cache lists a distfile that the Manifest has no `DIST` line for
- **THEN** the estimate uses the fallback for that file and the gate reports a warning

### Requirement: Manifest fetch reservation lifetime

Update SHALL reserve a unit's estimated manifest fetch, without the safety margin, on the manager distfiles device from unit start until its `ebuild … manifest` run ends, including while the package waits for an atom provider. When the run ends, successfully or not, the reservation SHALL end and later admissions SHALL rely on live free space. The command-level gate SHALL still add the safety margin.

#### Scenario: Reservation persists through an atom wait

- **WHEN** a reuse package has reserved its manifest fetch and waits for an atom provider before its manifest run
- **THEN** the reservation stays outstanding, because the bytes have not been written yet

#### Scenario: Reservation ends when the manifest run fails

- **WHEN** an `ebuild … manifest` run fails after fetching some distfiles
- **THEN** the unit's fetch reservation ends and a later admission sees the fetched bytes through live free space

#### Scenario: GitMv reservation ends after its manifest run

- **WHEN** a GitMv unit that reserved its planned fetch at unit start finishes its `ebuild … manifest` run
- **THEN** that reservation ends without waiting for the smoke gate

#### Scenario: Gate adds the margin and admission does not

- **WHEN** a unit's manifest fetch estimate is 30 MiB
- **THEN** the command-level gate counts 30 MiB plus the 256 MiB margin, and mutation-time admission reserves 30 MiB

### Requirement: Blocked packages cannot release capacity

When deciding whether a waiting request can ever be satisfied, update SHALL NOT count a package as able to release capacity while a prerequisite it needs cannot progress. Prerequisites are the shared materialize image, each image provider's work until that provider settles as specified by `ensure-materialize-image`, an overlay provider's signed commit that withholds a consumer, and bun-bin's signed commit when it is delayed until the image is ensured. A package held by none of these that is not itself waiting for space SHALL count as eligible.

#### Scenario: Dependency withheld until the image

- **WHEN** package A retains staging and waits at its gate for package B, B is held until the shared image is ensured, the final ensure waits for node-gyp to settle, and node-gyp needs more space than is free
- **THEN** update reports the stall for node-gyp instead of waiting, fails node-gyp, and continues independent packages
- **AND** when node-gyp's package directory and package cache match `HEAD`, the packages waiting for the image run with node-gyp's version at `HEAD` as specified by `ensure-materialize-image`

#### Scenario: Consumer withheld on a provider

- **WHEN** package A retains staging and waits for consumer C, C is withheld until provider P's signed commit, and P needs more space than is free
- **THEN** update reports the stall for P, fails P and its withheld consumers as for any provider failure, and continues independent packages

#### Scenario: Delayed bun-bin commit

- **WHEN** bun-bin has passed its gate and its signed commit is delayed until the image is ensured, the final ensure waits for qlot to settle, qlot needs more space than is free, and package A retains staging while it waits for a consumer withheld on bun-bin
- **THEN** update reports the stall for qlot instead of waiting

#### Scenario: Gate wait without a reservation

- **WHEN** a package has finished its file work and holds no space reservation, waits at its gate for a package that is waiting for space, and every other package that could release capacity is also waiting
- **THEN** update reports the stall instead of treating the gating package as able to release capacity

#### Scenario: Eligible package still releases capacity

- **WHEN** node-gyp needs more space than is free, package A retains staging and waits for package B, and B is queued to run and held by no prerequisite
- **THEN** node-gyp waits without holding an execution slot, and is admitted once B and A finish and their staging is released

#### Scenario: Prerequisite readiness wakes waiters

- **WHEN** a package waits for space while an image provider the image waits on settles
- **THEN** the waiter is re-evaluated, keeps waiting while the image build and the packages that depend on it can still release capacity, and is admitted after they release it

#### Scenario: Clean provider failure keeps the image pending

- **WHEN** node-gyp fails and is rolled back cleanly while package G waits for space and the final image still has to be ensured
- **THEN** node-gyp no longer holds the image back
- **AND** the image and the packages waiting for it still count as prerequisites that can progress, instead of being treated as failed

### Requirement: Stall report names the prerequisite chain

A disk admission stall report SHALL name the requesting package, the chain of prerequisites and dependents that leaves no release path in order from the requester, the filesystem, free bytes, outstanding bytes, additional bytes needed, and retained bytes in total and for each package that holds any.

#### Scenario: Chain through the image

- **WHEN** update reports the stall for node-gyp because package A, which retains 40 bytes, waits for package B and B is held until the image is ensured
- **THEN** the report names node-gyp, the materialize image, B and A in that order, and lists A's 40 retained bytes beside the total

#### Scenario: Direct dependent

- **WHEN** update reports a stall for package B because package A, which retains staging, waits for B
- **THEN** the report names B as needed by A and lists A's retained bytes
