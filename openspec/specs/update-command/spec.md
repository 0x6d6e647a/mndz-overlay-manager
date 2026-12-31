# update-command Specification

## Purpose

Define the `update` subcommand: spine and preflight, package targets, automatic version selection without PV arguments, stdout for successful bumps, soft skips vs hard failures, and progress presentation.

## Requirements

### Requirement: Update subcommand spine

The CLI SHALL provide an `update` subcommand that loads configuration, resolves the overlay path (config then optional `--overlay-path`), validates the overlay, discovers ebuilds, and runs action-scoped external-tool preflight before any package update work. Hard failures on that spine SHALL log an error and exit with status `1`. Empty inventory SHALL be treated as an error with exit status `1`.

#### Scenario: Successful spine with packages

- **WHEN** the user runs `update` against a valid overlay containing ebuilds and all required tools are on `PATH`
- **THEN** the program loads config, validates the overlay, discovers ebuilds, passes preflight, and proceeds to per-package update work

#### Scenario: Empty inventory

- **WHEN** the user runs `update` against a valid overlay with zero ebuilds
- **THEN** the program logs an error and exits with status `1` without applying updates

### Requirement: Overlay dirty preflight before update mutate

After the plan phase, `update` SHALL hard-fail with status `1`, before any overlay mutation or materialize `docker build`, when `git status --porcelain` reports dirty, staged, untracked, or deleted paths in:

1. each **selected** package’s directory, unless its plan failed,
2. the directory of each package atom this run’s materialize recipe will emerge from the overlay (`dev-lang/bun-bin` when the recipe emerges `dev-lang/bun-bin::mndz`, `dev-lisp/qlot` when the recipe emerges `dev-lisp/qlot::mndz`, `dev-build/node-gyp` when the recipe emerges `dev-build/node-gyp::mndz`), even if that package is not selected, and
3. the directory of `dev-lang/bun-bin`, selected or not, when a selected Bun package needs work.

Unrelated overlay paths outside those directories SHALL NOT fail this preflight. Commands other than `update` need not run this preflight. The error SHALL name at least one dirty path or package directory and tell the operator to restore or finish that tree relative to git HEAD.

#### Scenario: Leftover bun-bin rename fails update dolt

- **WHEN** the operator runs `update dev-db/dolt`, overlay bun-bin has `bun-bin-1.3.14.ebuild` deleted and untracked `bun-bin-1.4.0.ebuild`, and ensure will emerge overlay bun-bin
- **THEN** the command exits `1` without mutating dolt and without `docker build`
- **AND** the error names `dev-lang/bun-bin` or a path under that directory

#### Scenario: Leftover qlot rename fails when recipe emerges qlot

- **WHEN** the operator runs `update` that will full-path Autolith (recipe emerges overlay qlot) and overlay qlot has `qlot-1.8.4.ebuild` deleted and untracked `qlot-1.8.5.ebuild`
- **THEN** the command exits `1` without mutating Autolith and without `docker build`
- **AND** the error names `dev-lisp/qlot` or a path under that directory

#### Scenario: Leftover node-gyp rename fails when recipe emerges node-gyp

- **WHEN** the operator runs `update` that will full-path opencode (recipe emerges overlay node-gyp) and overlay node-gyp has `node-gyp-13.0.0.ebuild` deleted and untracked `node-gyp-13.0.1.ebuild`
- **THEN** the command exits `1` without mutating opencode and without `docker build`
- **AND** the error names `dev-build/node-gyp` or a path under that directory

#### Scenario: Unrelated overlay file does not fail

- **WHEN** only `README.md` at the overlay root is dirty and selected package dirs and ensure-emerge overlay atoms are clean
- **THEN** this preflight does not fail solely because of that README

#### Scenario: Clean tree proceeds

- **WHEN** every directory that this preflight covers is clean vs HEAD
- **THEN** mutate and ensure are not blocked solely by this preflight

#### Scenario: Damaged package does not stop the others

- **WHEN** an uncommitted edit of a `dev-util/opencode` ebuild makes its planning fail, and `dev-lang/deno-bin` is clean and outdated
- **THEN** `update` commits and pushes `dev-lang/deno-bin`
- **AND** `dev-util/opencode` fails, its uncommitted edit stays as it is, and the command exits with status `1`

#### Scenario: Tool that the image keeps

- **WHEN** the run needs the image only for Autolith, the recorded image contains overlay node-gyp, and overlay node-gyp has an uncommitted edit
- **THEN** the command exits `1` without mutating Autolith, whether or not the image would have to be rebuilt
- **AND** the error names `dev-build/node-gyp` or a path under that directory

#### Scenario: Tool that the image does not contain

- **WHEN** the run needs the image only for Autolith, there is no recorded image, and overlay bun-bin has an uncommitted edit
- **THEN** this preflight does not fail

#### Scenario: Uncommitted bun-bin that nothing uses

- **WHEN** the operator runs `update dev-lang/deno-bin`, `dev-lang/deno-bin` is outdated, and overlay bun-bin has an uncommitted edit
- **THEN** `update` commits and pushes `dev-lang/deno-bin`

#### Scenario: Bun package that needs no image

- **WHEN** `dev-util/opencode` needs work, no selected package needs the image, and overlay bun-bin has an uncommitted edit
- **THEN** the command exits `1` without mutating any package
- **AND** the error names `dev-lang/bun-bin` or a path under that directory

### Requirement: Update plan phase before conditional assets preflight and disk gate

After spine tools (`git`, `gpg`, `docker`), existing layout and manager-distfiles usability checks, and the managed Gentoo tree sync specified by `gentoo-tree`, and before conditional assets/language-tool hard requirements that depend on which packages need work, `update` SHALL run a **plan phase** over the selected package set that determines, for each package, whether it needs work, soft-skips, or hard-fails planning, using the same needs-work rules as outdated/apply (GitMv latest compare; `DepsAndAssets` runtime-lane plan plus local content and Manifest adequacy). When an overlay wait-edge provider is selected and needs work, selected consumers SHALL use the hypothetical working plan specified by `overlay-apply-waves`. The plan phase SHALL open and consult the check cache when enabled (and honor `--refresh`) before or as part of planning so valid entries avoid repeating upstream plan or latest network work; deps plans computed under hypothetical overlay ceilings SHALL NOT be stored, as specified by `check-cache`. Package-level planning concurrency SHALL be bounded by the resolved net jobs limit (`--net-jobs`), with options, config keys and host-derived defaults as specified by `cli-concurrency`, independently of `--jobs`, which bounds executing update steps after planning. Planning SHALL stay outside the apply ebuild exclusion specified by `update-apply`. Overlay wait-edge refuse, plan-delta, and fail-closed provider-fetch outcomes specified by `overlay-apply-waves` SHALL be recorded as plan hard-fails for those consumers.

After the plan phase:

1. Run the overlay dirty preflight specified above.
2. When at least one package that needs work **and is admissible** (not withheld on an overlay wait-edge provider that still needs work) will attempt `DepsAndAssets` apply, hard-require a resolvable GitHub token and configured `assets-path` git work tree, and prepare SSH when assets work requires it. When overlay wait-edge consumers are withheld but their hypothetical working plan needs assets, the program MAY require token and `assets-path` at this time.
3. Classify reuse vs full for assets units that need heavy work among **admitted** packages **and** among withheld consumers that have a hypothetical working plan (so t0 ensure floors include those full-path units), as defined by `disk-space-preflight` and `ensure-materialize-image`.
4. When at least one planned unit that needs work (admitted or withheld hypo-planned) is classified **full path**, require a materialize image that provides its toolchains. The program SHALL NOT require host `go`, `npm`, `bun`, `pycargoebuild`, fetchers, or `xz` on `PATH` solely because a unit is full path (those tools live in the image). Ensure of the materialize image SHALL follow `ensure-materialize-image`: independent GitMv and reuse MAY enter mutate without waiting on ensure; overlay bun-bin file work SHALL complete before a bun-layer `docker build`; full-path language materialize SHALL wait on successful ensure and on overlay wait-edge signed commit as specified by `overlay-apply-waves`, and SHALL NOT occupy a package job while waiting.
5. Run the disk-space feasibility gate on heavy units from admitted packages that need work and from withheld hypo-planned consumers that need work, and the image-build free-space check when ensure will `docker build`, as specified by `disk-space-preflight` and `ensure-materialize-image`.
6. Run the mutate/apply phase for **admitted** packages (soft-skips and successes as applicable). Packages withheld per `overlay-apply-waves` SHALL NOT be mutated until the provider’s signed overlay commit. Full-path admitted packages SHALL NOT start container materialize until ensure has succeeded. Packages already hard-failed in plan or classification SHALL NOT be re-planned or re-mutated; their hard-fail outcomes SHALL count toward the final exit status aggregation. The program SHALL still enter mutate/apply after a successful spine even when no package needs work (soft-skip presentation), and SHALL NOT use a special-case early exit solely because the needs-work set is empty.

When an overlay wait-edge provider later succeeds with a signed overlay commit, the program SHALL admit withheld consumers using their hypothetical working plans as specified by `overlay-apply-waves`, then evaluate conditional token/assets/materialize-image requirements and the disk-space gate for those consumers’ needs-work units before admitting them to language materialize. The program SHALL NOT rediscover overlay ceilings and re-plan those consumers from disk solely because the provider committed. A conditional-preflight, ensure, or disk-gate failure at that admit SHALL hard-fail the affected consumers and SHALL NOT roll back already-committed overlay units.

#### Scenario: Plan runs before disk gate

- **WHEN** the user runs `update` with indicators and packages that require planning
- **THEN** needs-work determination completes before the disk-space feasibility gate runs

#### Scenario: Empty needs-work still enters apply

- **WHEN** the plan phase finds no package that needs work and the spine otherwise succeeds
- **THEN** the program still runs the apply/mutate phase (soft-skips) rather than exiting solely as a special empty case before apply

#### Scenario: Plan hard-fail not re-mutated

- **WHEN** classification hard-fails package `dev-util/crush` during plan and other packages need work
- **THEN** mutate does not re-attempt `dev-util/crush` and the crush hard-fail is included in final outcomes

#### Scenario: Withheld consumer not mutated on initial plan

- **WHEN** bun-bin needs work and ralph-tui is withheld on bun-bin
- **THEN** mutate does not apply ralph-tui until after bun-bin’s signed overlay commit
- **AND** ralph-tui is not disk-re-planned solely because bun-bin committed

#### Scenario: Post-provider re-entry does not roll back bun-bin

- **WHEN** bun-bin has committed successfully, ralph-tui’s hypothetical plan needs full-path work, and ensure fails at admit
- **THEN** ralph-tui hard-fails
- **AND** the bun-bin overlay commit remains

#### Scenario: GitMv starts while image is ensured

- **WHEN** grok-build-bin and a full-path Go package both need work and the materialize image is missing
- **THEN** grok-build-bin may mutate while ensure runs
- **AND** the Go package does not start container materialize until ensure succeeds

### Requirement: Update preflight requires git gpg and docker

The `update` command SHALL verify that `git`, `gpg`, and `docker` are available on `PATH` before package mutation (spine tools). It SHALL NOT require host `ebuild` or `egencache`; those run in the Portage tools container specified by `portage-tools-container`. Spine tools SHALL be checked before the plan phase.

When at least one selected package **that needs work** will attempt a `DepsAndAssets` apply (including same-PV content/revision fixes), `update` SHALL additionally verify that `assets-path` is configured and names a git work tree, and that a GitHub token can be resolved. When any such package will use the **full** materialize path, a usable product materialize image providing its toolchains SHALL be available as specified by `hermetic-asset-materialize` and `ensure-materialize-image` (ensure for the default tag; inspect-only for `MNDZ_MATERIALIZE_IMAGE`). Missing conditional hard requirements SHALL log an error and fail with status `1` before those units’ mutation (spine-wide before mutate has started; per-consumer at overlay wait-edge re-entry). When no package that needs work will attempt `DepsAndAssets`, the program SHALL NOT fail preflight solely because a toolchain materialize image, assets path, or token are missing. Packages that only need the reuse path SHALL NOT require toolchains in the materialize image or host language tools (`go`/`npm`/`bun`/`pycargoebuild`) solely for that reuse work.

The program SHALL NOT require host `xz`, `go`, `npm`, `bun`, `pycargoebuild`, or cargo fetchers on `PATH` solely because a DepsAndAssets unit is full path. Host cargo wget/aria2 advisories SHALL NOT fire solely because those binaries are absent from the host `PATH` when full-path cargo runs in the image.

Conditional assets and materialize-image requirements that depend on needs-work or full vs reuse SHALL be evaluated **after** the plan phase (and after reuse/full classification for the materialize image), not solely from technique presence in the full selected inventory. Docker image **ensure** SHALL NOT block GitMv or reuse mutate.

#### Scenario: Go tools required only when Go technique selected

- **WHEN** the user runs `update dev-util/crush` and crush will attempt full-path `DepsAndAssets` Go work
- **THEN** preflight requires `docker` on `PATH` and a usable materialize image (ensured if the default tag is used) and does not fail solely because host `go` is missing

#### Scenario: npm required for openspec full path

- **WHEN** the user runs `update dev-util/openspec` and openspec will attempt full-path npm cache construction
- **THEN** preflight requires `docker` and does not fail solely because host `npm` is missing

#### Scenario: bun required for ralph-tui full path

- **WHEN** the user runs `update dev-util/ralph-tui` and ralph-tui will attempt full-path bun cache construction
- **THEN** preflight requires `docker` and does not fail solely because host `bun` is missing

#### Scenario: bun required for opencode full path

- **WHEN** the user runs `update dev-util/opencode` and opencode will attempt full-path bun install-tree construction
- **THEN** preflight requires `docker` and does not fail solely because host `bun` is missing

#### Scenario: pycargoebuild required when cargo package selected

- **WHEN** the user runs `update dev-util/mise` and mise uses `DepsAndAssets Cargo` and needs work only via the reuse path
- **THEN** preflight does not fail solely because host `pycargoebuild` or a fetcher is missing

#### Scenario: Binary package skips language tools

- **WHEN** the user runs `update dev-util/grok-build-bin` and no `DepsAndAssets` package needs work
- **THEN** preflight does not require toolchains in the materialize image

#### Scenario: Assets path required for deps packages

- **WHEN** the user runs `update` for a `DepsAndAssets` package that needs work and `assets-path` is unset
- **THEN** the program logs an error about the missing assets path and exits with status `1` before package mutation

#### Scenario: Bare update with only binary needs work skips go

- **WHEN** the user runs bare `update`, only a non-`DepsAndAssets` package needs work, and inventory still contains up-to-date Go packages
- **THEN** preflight does not require Go in the materialize image

#### Scenario: Reuse-only Go does not require go binary

- **WHEN** a Go `DepsAndAssets` package needs work only via the reuse path
- **THEN** preflight does not require Go in the materialize image or host `go` on `PATH`

#### Scenario: Full-path cargo without aria2c soft-advises

- **WHEN** the user runs `update` and at least one cargo unit is classified full path
- **THEN** preflight does not hard-fail for missing host `aria2c` and does not emit the host wget/aria2 speed advisory solely because those tools are absent from the host `PATH`

#### Scenario: Full-path cargo requires docker

- **WHEN** the user runs `update dev-util/mise` and a cargo unit is classified full path
- **THEN** preflight requires `docker` and a usable materialize image

#### Scenario: Missing docker fails the spine

- **WHEN** the user runs `update` and `docker` is not on `PATH`
- **THEN** the program logs an error naming `docker` and exits with status `1` before the plan phase

#### Scenario: Host Portage tools not required

- **WHEN** the user runs `update` on a host without `ebuild` or `egencache` and `git`, `gpg`, and `docker` are on `PATH`
- **THEN** spine preflight does not fail because `ebuild` or `egencache` is missing

### Requirement: Update package targets

The `update` subcommand SHALL accept zero or more package targets and the subcommand-local `--exclude` flag specified by `package-exclude`. The packages considered for planning and mutation SHALL be that selection. With zero positional targets, the base is every discovered package; among the packages that remain, the program SHALL consider non-`DepsAndAssets` packages that are outdated relative to their configured update source, and `DepsAndAssets` packages that have any runtime-lane gap. With one or more positional targets, each target SHALL be either a full key `category/package` or a package name `package` that is unambiguous among discovered packages. An ambiguous bare package name SHALL be a hard failure for that token. Explicit targets that remain selected and do not need work under their applicable rules SHALL be soft-skipped with a warning or informational message. An excluded package SHALL NOT be planned or mutated.

#### Scenario: Zero targets includes deps-lane gaps

- **WHEN** the user runs `update` with no arguments and a `DepsAndAssets` package has a lane gap while at latest single remote for GitMv purposes
- **THEN** that package is still considered for update work

#### Scenario: Exclude drops a package before planning

- **WHEN** the user runs `update --exclude dev-util/codex` and that package would otherwise need work
- **THEN** the program does not plan or mutate `dev-util/codex`
- **AND** other discovered packages that need work are still considered

#### Scenario: Excluded provider is not pulled back

- **WHEN** the user runs `update --exclude dev-lang/bun-bin` and a selected DepsAndAssets Bun consumer remains
- **THEN** the program does not add `dev-lang/bun-bin` to the selection
- **AND** it does not mutate `dev-lang/bun-bin`

### Requirement: Update stdout for successful bumps

For each non-`DepsAndAssets` package successfully updated, committed, and pushed, the program SHALL write one version line `category/package LOCAL -> REMOTE` to standard output, in the version form of `outdated` (PV, no leading `v`). `DepsAndAssets` packages SHALL follow the runtime-lane update stdout requirement, which allows several labeled lines. `leftover-versions` specifies the lines for removed versions. Work that is soft-skipped, hard-failed, or held SHALL NOT produce a line.

#### Scenario: GitMv single line

- **WHEN** a GitMv package updates from `1.0` to `1.1`
- **THEN** stdout contains exactly one success line without a runtime-lane label

#### Scenario: Push failure prints no success line

- **WHEN** a GitMv package commits `1.1` and the overlay push fails
- **THEN** stdout contains no success line for that package

### Requirement: Go tree-lane update selection

For packages with technique `DepsAndAssets`, `update` SHALL use the runtime-lane planner for that ecosystem to determine target PVs and whether the package needs work. With zero package arguments, `update` SHALL include a deps package that remains after `--exclude` when any lane has a gap (missing target PV ebuild, content or Manifest fix needed—including BDEPEND not matching the PV’s known requirement—or exact-set prune required), not only when newest local is less than upstream latest. A package removed by `--exclude` SHALL NOT be included. Explicit targets that are fully satisfied under the plan (including Manifest distfile DIST completeness and BDEPEND match when the requirement is known) SHALL be soft-skipped.

#### Scenario: Plan-satisfied soft skip

- **WHEN** every planned PV is present with adequate content and Manifest dist entries
- **THEN** the package may soft-skip as already matching the plan

#### Scenario: Excluded deps package is not planned

- **WHEN** the user runs `update --exclude dev-util/codex` and that DepsAndAssets package has a runtime-lane gap
- **THEN** the program does not plan `dev-util/codex`

### Requirement: Go tree-lane update stdout

For `DepsAndAssets` packages, successful update stdout SHALL emit lane-labeled lines as defined for runtime-lane reporting (including runtime package name in the label). An architecture-only revision SHALL print the line of `ebuild-architectures` instead. When a success line corresponds to a PV materialized via the **reuse** path, the program SHALL append the token ` [assets reused]` to that line. Lines for PVs materialized via the full build+publish path SHALL NOT include that token.

#### Scenario: Reuse token

- **WHEN** a planned PV is materialized via reuse of an existing release asset
- **THEN** each success stdout line for that PV includes the substring ` [assets reused]`

#### Scenario: Architecture-only revision

- **WHEN** `update` pushes a revision whose only change is its architectures
- **THEN** stdout has exactly the line that `outdated` printed for it

### Requirement: Soft skips do not abort siblings

Packages that are unmapped, configured as unsupported, or not outdated SHALL be soft-skipped with a warning (or informational log), and other packages SHALL continue. Account packages (category `acct-user` or `acct-group`) are not unmapped packages. Soft skips alone SHALL NOT cause a non-zero exit status.

#### Scenario: Unsupported package is skipped

- **WHEN** a package is outdated but its technique is unsupported
- **THEN** the program logs a warning naming the package and continues with remaining packages

#### Scenario: Unmapped package is skipped

- **WHEN** a package outside the account categories has no hardcoded policy entry
- **THEN** the program logs a warning that no hardcoded policy exists for that package and continues

### Requirement: Update names a package that is ahead of upstream

When the newest local version of a `GitMvAndManifest` package without release channels is newer than upstream's latest version, `update` SHALL soft-skip the package with a warning that it is ahead of upstream and names both versions. It SHALL NOT say that the package is at the latest version. When the package also waits for an architecture as specified by `update-source`, `update` SHALL log that warning as well.

#### Scenario: Local version is newer than upstream

- **WHEN** `dev-lang/bun-bin` is at `1.5.0`, upstream's latest version is `1.4.4`, and the user runs `update`
- **THEN** the log has the warning `dev-lang/bun-bin: local version is ahead of upstream (1.5.0 > 1.4.4)`
- **AND** the ebuild stays as it is, and the package alone does not cause a non-zero exit status

#### Scenario: Ahead of upstream and waiting for an architecture

- **WHEN** `dev-util/grok-bot-bin` is at `1.16.0`, the amd64 feed reports `1.17.0`, the arm64 feed reports `1.15.0`, and the user runs `update`
- **THEN** the log has the warning `dev-util/grok-bot-bin: using 1.15.0 until every architecture has a newer version (amd64 1.17.0, arm64 1.15.0)`
- **AND** the log has the warning `dev-util/grok-bot-bin: local version is ahead of upstream (1.16.0 > 1.15.0)`

#### Scenario: Local version is upstream's latest

- **WHEN** a package's newest local version is upstream's latest version and it does not wait for an architecture
- **THEN** `update` soft-skips it as already at the latest upstream version

### Requirement: Hard failures continue others then exit one

Hard per-package or per-unit failures (including dirty involved paths, `ebuild manifest` failure, git commit or signing failure, assets publication failure, local Manifest hash mismatch before the gate, published-download verification failure, host Go older than the package `go.mod` requirement during `DepsAndAssets` Go apply, inability to obtain go.mod when BDEPEND alignment is required, and fetch/compare errors when an update was attempted) SHALL be logged as errors. Other packages SHALL continue. After all selected packages are processed, if any hard failure occurred, the program SHALL exit with status `1`; otherwise exit with status `0` when the spine succeeded. Host Go version sufficiency for a given package’s `go.mod` is evaluated during that package’s apply (after clone on the full path), not as a spine-wide preflight that aborts all packages before any work. When one planned PV unit of a multi-PV Go package succeeds (including its signed overlay commit) and a later unit hard-fails, the program SHALL still exit with status `1` while retaining the successful unit’s commit.

#### Scenario: One package fails others complete

- **WHEN** package A hard-fails during apply and package B completes successfully
- **THEN** package B still receives a success stdout line and a signed commit when applicable, and the program exits with status `1`

#### Scenario: Only soft skips exit zero

- **WHEN** every selected package is soft-skipped and the spine succeeded
- **THEN** the program exits with status `0`

#### Scenario: Assets publish hard-fail continues siblings

- **WHEN** package A hard-fails on assets release upload and package B uses `GitMvAndManifest` successfully
- **THEN** package B still completes and the program exits with status `1`

#### Scenario: Host Go too old hard-fails one Go package

- **WHEN** package A is `DepsAndAssets` Go and hard-fails because host Go is older than its `go.mod` requirement, and package B is selected and can succeed
- **THEN** package A is logged as an error, package B may still complete, and the program exits with status `1`

#### Scenario: Partial multi-PV still exits one

- **WHEN** a Go package commits one planned PV successfully and hard-fails on a second planned PV
- **THEN** the program exits with status `1` and success stdout may include lines for the committed PV

### Requirement: Unselected provider atom-closure refuse

When a selected `update` package would overlay-mutate an ebuild whose overlay-internal atoms are unsatisfied, and the provider is **not** in this `update` selection (or is selected but its planned remaining PVs still would not satisfy), the program SHALL hard-fail that package as specified by `overlay-atom-closure` without adding the provider to the selection. Other selected packages SHALL continue. A run that targeted only that consumer SHALL exit with status `1`. Soft-skip SHALL NOT be used for this refuse.

#### Scenario: Targeted hk refuses while usage cannot satisfy

- **WHEN** the user runs `update dev-util/hk`, usage is not selected, and hk’s to-be-written ebuild has an overlay-internal usage atom that overlay usage PVs do not satisfy
- **THEN** hk hard-fails naming `dev-util/usage`
- **AND** the run does not apply `dev-util/usage`
- **AND** the command exits with status `1`

#### Scenario: Already-satisfiable targeted hk proceeds

- **WHEN** the user runs `update dev-util/hk` and hk’s to-be-written ebuild’s overlay-internal atoms are satisfied by on-disk provider PVs
- **THEN** hk MAY overlay-mutate without waiting on an unselected provider

### Requirement: Go version gate is not spine preflight

Spine preflight for `update` SHALL continue to require only that `go` is present on `PATH` when any selected package needs full-path `DepsAndAssets` Go work. Preflight SHALL NOT parse remote or local `go.mod` files to enforce a global minimum Go version before package work begins. Per-package host vs `go.mod` checks are defined by the `go-vendor-assets` capability.

#### Scenario: Preflight passes with go on PATH even if later package needs newer Go

- **WHEN** the user runs `update` for a Go package, `go` is on `PATH`, and other Go preflight requirements are met
- **THEN** preflight succeeds even if that package’s upstream `go.mod` will later require a newer Go than the host provides

### Requirement: Automatic version selection without PV arguments

Package selection for `update` SHALL use only package targets (`category/package`, unambiguous bare package name, or empty for all that need work) as specified by the package-targets requirement. The `update` command SHALL NOT accept a user-specified target version or PV as a CLI argument. For packages that are not `DepsAndAssets`, when an update applies, the program SHALL upgrade to the latest version obtained from the package’s configured update source. For `DepsAndAssets` packages, target versions SHALL be those produced by the runtime-lane planner (per-lane maxima under runtime ceilings), which MAY be older than upstream latest when latest’s requirement exceeds a ceiling.

#### Scenario: Lane may select older than latest

- **WHEN** upstream latest requires a runtime newer than the plain ceiling but an older candidate fits
- **THEN** update may target the older candidate for that lane

#### Scenario: No PV CLI argument

- **WHEN** the user runs `update` with package tokens only (or no tokens)
- **THEN** the program does not interpret any token as a target PV or version pin

### Requirement: Soft skip does not treat DepsAndAssets as unsupported

Packages configured with `DepsAndAssets` (Go, Npm, Bun, or Cargo) SHALL NOT be soft-skipped with an “unsupported” reason for vendor, deps, or crates assets. Soft skips for those packages remain available for not-outdated / already-fixed cases as defined by apply logic.

#### Scenario: openspec not unsupported

- **WHEN** the user runs `update dev-util/openspec` and the package needs a version bump with deps assets
- **THEN** the program does not soft-skip it solely because deps assets are required

#### Scenario: mise not unsupported

- **WHEN** the user runs `update dev-util/mise` and the package needs crates assets work
- **THEN** the program does not soft-skip it solely because crates assets are required

### Requirement: Update preflight progress when enabled

When activity indicators are enabled, `update` SHALL show a sequential preflight progress bar covering preflight steps (tool checks and any conditional assets/token/ssh-agent preparation that runs before package mutation). The bar SHALL clear when preflight finishes or fails (failure logs after clear or without a panel when indicators are disabled).

#### Scenario: Preflight shows step progress on TTY

- **WHEN** the user runs `update` with indicators enabled
- **THEN** a sequential preflight progress bar is displayed before package mutation work begins

### Requirement: Update package-apply multi-progress when enabled

When activity indicators are enabled, `update` package-apply work SHALL show multi-progress (top-level done/total and per-package rows) as specified by `cli-activity`. For `DepsAndAssets` (and similarly long techniques), the package row SHALL update short sub-phase labels and advance per-package step progress during work without requiring nested progress bars. For full-path Go vendor materialize, labels and steps SHALL follow the fine-grained sequence specified by `cli-activity` (clone, go mod download, compress, commit assets, push assets, upload release asset, regenerating manifest). For reuse-path materialize, labels and steps SHALL follow the reuse sequence specified by `cli-activity`.

#### Scenario: Go package shows sub-phase label

- **WHEN** indicators are enabled and a `DepsAndAssets` Go package is being applied
- **THEN** the package’s multi-progress row includes a short sub-phase description that can change as the technique advances

#### Scenario: Go full path advances materialize sub-phases

- **WHEN** indicators are enabled and a `DepsAndAssets` Go package PV is materialized on the full vendor+publish path
- **THEN** the package row’s sub-phase description and step progress advance through vendor construction and assets publish sub-phases as specified by `cli-activity`, not only a single frozen vendoring or publishing label for those phases

### Requirement: Update commit progress when enabled

When activity indicators are enabled and one or more packages proceed to signed commit, `update` SHALL show a sequential commit progress bar (done/total and current package), not multi-row spinners, and SHALL clear it when the commit phase ends.

#### Scenario: Commit phase bar on TTY

- **WHEN** indicators are enabled and two packages are committed
- **THEN** a sequential commit progress bar advances through both commits and then clears

### Requirement: Deferred update outcome emission

When activity indicators were shown for a phase, the program SHALL emit success stdout lines and soft/hard log messages for that work only after the relevant panel is cleared. Soft-skip and hard-fail packages SHALL remain visible on multi-progress rows until the phase panel clears. Machine stdout success format SHALL remain `category/package LOCAL -> REMOTE` (PV form, no leading `v`).

#### Scenario: Success stdout after clear

- **WHEN** indicators are enabled and a package is successfully updated and committed
- **THEN** its success stdout line is written only after progress panels for the completed work have been cleared

#### Scenario: Soft skip stays on panel then logs

- **WHEN** indicators are enabled and a package is soft-skipped during phase 1
- **THEN** the package remains on the multi-progress panel in a non-success state until clear, after which the warning is logged

### Requirement: Session-agent teardown on update exit

When `update` runs package work that may create GPG-signed commits, the program SHALL use the session agent specified by `gpg-sign-readiness` and SHALL terminate that agent on process exit (success or failure) when this run started one. Teardown SHALL run even when some packages hard-failed after an unlock. Teardown SHALL also terminate the session agent if the `update` process is killed after the agent has started. The program SHALL NOT clear passphrases in the desktop agent and SHALL NOT reload the desktop agent.

#### Scenario: Exit stops the session agent

- **WHEN** `update` unlocked the session agent and then finishes
- **THEN** the program terminates that agent on exit
- **AND** the desktop agent's cached passphrases are unchanged by this run

#### Scenario: Exit after failure still stops the session agent

- **WHEN** `update` unlocked the session agent and a later package hard-fails
- **THEN** process exit still terminates the session agent

#### Scenario: Killed update does not leave the session agent

- **WHEN** `update` has started the session agent and the `update` process is then killed
- **THEN** the session agent is terminated

### Requirement: Update preflight requires usable manager distfiles directory

Before any package mutation, `update` SHALL resolve the effective manager distfiles path (CLI `--distfiles-path`, else config `distfiles-path`, else the default XDG cache path defined by `manager-distfiles`), ensure the directory exists, and verify that the process can create a file in that directory and rename it to another name in the same directory (modeling Portage atomic distfile placement). If ensure or probe fails, the program SHALL log an error that names the distfiles path and explains that a sticky or non-writable DISTDIR prevents safe `ebuild … manifest` fetches, and SHALL exit with status `1` without applying package updates. Commands that do not run `ebuild … manifest` SHALL NOT be required to run this probe.

#### Scenario: Probe failure blocks update before mutation

- **WHEN** the user runs `update` and the effective distfiles directory cannot support create-then-rename (for example sticky directory with foreign-owned names, or not writable)
- **THEN** the program logs an error naming the distfiles path and exits with status `1` before renaming ebuilds, regenerating Manifests, publishing assets, or creating commits

#### Scenario: Successful probe allows package work

- **WHEN** the user runs `update` against a valid overlay with tools present and the distfiles probe succeeds
- **THEN** the program proceeds to per-package update work using that distfiles path for manifests

### Requirement: Update runs disk-space feasibility before package mutation

After the plan phase, conditional assets/language preflight, and reuse/full classification succeed as applicable, and before concurrent per-package mutation that can open heavy temporary trees or fetch distfiles, `update` SHALL run the disk-space feasibility gate defined by `disk-space-preflight` for the **heavy units of packages that need work** only (not the full selected inventory). Failure of that gate SHALL log an error and exit with status `1` without applying package updates. When activity indicators are enabled, the preflight progress presentation SHALL include a step covering disk-space evaluation (either as its own step or clearly part of sequential preflight after plan).

#### Scenario: Insufficient free space blocks update

- **WHEN** the user runs `update` for packages that need full-path materialize and free space on the effective temp root is below the concurrent sum required by `disk-space-preflight`
- **THEN** the program logs an actionable free-space error and exits with status `1` before package mutation

#### Scenario: Sufficient free space allows package work

- **WHEN** the user runs `update` with tools and distfiles probe ok and free space satisfies max and concurrent-sum needs on hard-check filesystems for needs-work units
- **THEN** the program proceeds to per-package update work

#### Scenario: No heavy write units skips hard gate failure

- **WHEN** packages that need work require no heavy temp materialize and no manager distfiles fetch that requires additional free space under `disk-space-preflight` estimation
- **THEN** the program does not hard-fail solely for low temp free space that would only matter for full materialize of packages that do not need work

#### Scenario: Free space enough for needs-work only

- **WHEN** free space is sufficient for the single package that needs heavy work but would be insufficient if every `DepsAndAssets` inventory package were estimated as full-path concurrently under the effective `--jobs`
- **THEN** the disk-space gate passes and mutate proceeds for the needs-work set

### Requirement: Update uses check cache

The `update` command SHALL open the shared check cache (when enabled) **before** the plan phase and SHALL consult it during plan (and mutate when applicable) for packages that perform latest-version fetch or runtime-lane planning when `--refresh` was not passed. On a valid hit, plan SHALL use the cached remote PV or runtime-lane plan without repeating that network work. After successful live fetch or plan during plan or apply, and after successful package apply when rewriting is required, the command SHALL store or rewrite eligible entries when the cache is enabled. The command SHALL emit exactly one check-cache hit/fetch info summary at the end of the run as specified by `check-cache`. Functional soft-skip and hard-fail rules for packages SHALL remain unchanged aside from the source of remote or plan data and the plan-before-mutate structure.

#### Scenario: Outdated then update reuses plan

- **WHEN** the user runs `outdated` and then `update` within the effective TTL without `--refresh` and without local fingerprint changes for a package that was checked
- **THEN** `update` may plan and apply that package using cached remote or plan data without repeating the corresponding upstream discovery network work

#### Scenario: Update stores on live plan

- **WHEN** `update` performs a live deps plan because of a cache miss and the plan succeeds
- **THEN** an eligible deps cache entry is stored when the cache is enabled

### Requirement: Update refresh flag

The `update` subcommand SHALL accept a `--refresh` flag that forces live upstream latest fetch and deps plan work for packages that need that work, ignoring existing cache entries for reads, and SHALL write fresh eligible entries when the cache is enabled. `--refresh` SHALL also force a managed Gentoo tree sync before planning, regardless of the tree's age, as specified by `gentoo-tree`.

#### Scenario: Update refresh forces live fetch

- **WHEN** the user runs `update --refresh` for a package with a valid latest cache entry
- **THEN** the program performs a live latest-version fetch (or live plan for deps) rather than using the existing entry for reads

#### Scenario: Update refresh syncs the tree

- **WHEN** the user runs `update --refresh` and the managed tree was synced ten minutes ago
- **THEN** the program syncs the tree before the plan phase

### Requirement: Update decrypts config token when this run will call GitHub

When `update` will call `api.github.com` this run (live latest-version fetch or runtime-lane plan for a GitHub update source, `/rate_limit` health, or assets-repository release lookup, download, create, or upload) and the winning token source is the encrypted config `github-token` envelope, the program SHALL prompt for the wrap password on a controlling TTY before those GitHub operations and SHALL keep the decrypted token for the process lifetime of that run. The program SHALL pause interactive activity indicators during that prompt, matching other TTY unlocks. When an environment token wins, `update` SHALL NOT prompt. When this run will not call `api.github.com`, `update` SHALL NOT decrypt the config envelope.

GitHub health, rate-limit class, and token-rejected failures specified by `github-api-resilience` SHALL abort `update` with exit status `1` (plan or mutate) and SHALL NOT continue remaining GitHub plan or apply work. Git Operations Statuspage checks SHALL run only when this run will `git push` assets, as specified by `github-api-resilience`.

#### Scenario: Assets publish prompts once

- **WHEN** `update` will publish at least one assets release, no env token is set, and config has a `mndz1.` envelope
- **THEN** the program prompts for the wrap password on a controlling TTY before release create
- **AND** it does not prompt again solely to publish a later package in the same run

#### Scenario: Live GitMv plan decrypts

- **WHEN** `update` selects only `GitMvAndManifest` packages, at least one needs a live GitHub latest fetch, no env token is set, and config has a `mndz1.` envelope
- **THEN** the program prompts for the wrap password before that fetch

#### Scenario: GitMv-only update skips decrypt

- **WHEN** `update` selects only `GitMvAndManifest` packages, every selected GitHub latest payload is a valid check-cache hit, `--refresh` was not passed, and no assets GitHub access is required
- **THEN** the program does not prompt for the wrap password

### Requirement: Update requires parseable assets origin when assets GitHub is required

When `update` requires assets-path because a package that needs work will attempt `DepsAndAssets` apply, it SHALL parse `github.com/{owner}/{repo}` from that worktree’s `origin` as specified by `assets-publish`. Parse failure SHALL fail the spine with exit status `1` before package mutation, with an error that does not include a secret.

#### Scenario: Missing origin hard-fails before mutate

- **WHEN** `update` will attempt `DepsAndAssets` apply and `assets-path` has no `origin` remote
- **THEN** the program logs an error and exits with status `1` before package mutation

### Requirement: Update compile cache flag

`update` SHALL accept the subcommand-local flag `--no-compile-cache`. With it, the gated smoke runs of that command SHALL run as `smoke --no-compile-cache` runs do. Without it, gated runs SHALL use the compile cache as `smoke` does.

#### Scenario: Opt-out

- **WHEN** the operator runs `update --no-compile-cache hk`
- **THEN** the gated run containers have no `mndz-smoke-compile-cache` mount

#### Scenario: Flag with targets

- **WHEN** the operator runs `update --no-compile-cache --exclude dev-util/mise`
- **THEN** option parsing succeeds

### Requirement: Account packages are left out of update silently

`update` SHALL NOT plan, change, or commit a package in category `acct-user` or `acct-group`, and SHALL NOT log a warning for leaving it out. Target resolution SHALL accept such a package like any other.

#### Scenario: Whole overlay

- **WHEN** the operator runs `update` without targets and the overlay contains `acct-user/witen-warden`
- **THEN** no output names `acct-user/witen-warden` and its ebuild is unchanged

#### Scenario: Only account packages selected

- **WHEN** the operator runs `update acct-user/witen-warden` and the spine succeeds
- **THEN** nothing is written to stdout and the exit status is `0`
