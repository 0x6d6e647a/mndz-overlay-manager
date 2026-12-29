# update-smoke-gate Specification

## Purpose

Smoke-test every `update` unit before anything about it is published or committed, so only ebuilds that install and pass their checks reach the overlay history and the assets repository.

## Requirements

### Requirement: Every unit that needs work passes a gate before publishing

Each `update` unit that needs work, whether `GitMvAndManifest` or `DepsAndAssets` (full or reuse path), SHALL pass a smoke gate before its assets sidecars are written, before any assets commit, push, or release, and before its signed overlay commit. There SHALL be no option that skips the gate. A unit that does not pass SHALL hard-fail.

#### Scenario: GitMv unit is gated

- **WHEN** `update` renames `deno-bin-2.9.2.ebuild` to `deno-bin-2.9.3.ebuild` and regenerates its Manifest and md5-cache
- **THEN** no overlay commit for `dev-lang/deno-bin: 2.9.3` exists until the gate for `dev-lang/deno-bin-2.9.3` has passed

#### Scenario: Full-path unit publishes nothing before the gate

- **WHEN** a full-path unit for `dev-util/hk-2.13.0` has built `hk-2.13.0-crates.tar.xz` and its gate fails
- **THEN** no sidecar, assets commit, assets push, or GitHub release exists for `hk-2.13.0`

#### Scenario: Reuse-path unit is gated

- **WHEN** a unit takes the reuse path for an existing release
- **THEN** its overlay commit is created only after its gate passes

### Requirement: Gate order within a unit

A PV unit SHALL run in this order: prepare inputs (build and seed distfiles, obtain published assets for reuse, or rename for GitMv); write the ebuild, run `ebuild … manifest`, check Manifest digests against local inputs, and run package `egencache`; run the smoke gate on the per-unit snapshot, staging distfiles to publish; publish and verify assets (full path, per `assets-publish`); create the signed commit; push (per `overlay-push`). A PV unit SHALL NOT reach a later step after an earlier one failed.

#### Scenario: Manifest precedes publish

- **WHEN** a full-path unit runs
- **THEN** its Manifest is regenerated from the locally built distfile before the gate and before any assets sidecar, commit, push, or release for that unit

#### Scenario: Gate failure stops the unit

- **WHEN** a unit's gate fails
- **THEN** the unit performs no assets publish, verification, overlay commit, or overlay push

### Requirement: Gate runs are the new PV per lane ceiling

A PV unit's gate SHALL consist of the smoke runs that the `smoke` command would plan for the unit's PV alone. That is one run per distinct lane ceiling the PV serves, or one run when it serves no lane, with the checks of the package's smoke definition, and the languages-off run that `smoke-command` specifies for an ebuild with language flags. Other on-disk versions SHALL NOT be run for a PV unit. The gate passes only when every one of its runs passes.

#### Scenario: Two lane ceilings

- **WHEN** the unit's PV `dev-util/beads-1.3.5` serves the plain Go lane (ceiling `1.26.11`) and the tilde lane (ceiling `1.27.4`)
- **THEN** the gate runs `dev-util/beads-1.3.5` twice, once per ceiling, and passes only if both pass

#### Scenario: Older versions are not run

- **WHEN** a PV unit is gated and `dev-util/beads-1.0.4` is also on disk
- **THEN** the gate does not run `1.0.4`

#### Scenario: Build fails only with languages off

- **WHEN** a unit's native run passes with all languages and its languages-off run fails to build
- **THEN** the gate fails and nothing for that unit is published or committed
- **AND** the gate error names the `(languages off)` run

### Requirement: Gate runs see HEAD plus the unit's own changes

Each gated run SHALL see a read-only snapshot of the candidate tree built from the committed parent plus the gated unit's exact path changes, including deletions. Unrelated worktree and index changes SHALL be absent. If HEAD advances before signing, the program SHALL recheck closure against the latest candidate. It SHALL treat the passed gate as still valid when the latest candidate and the smoked candidate agree on every path the gate could observe, and SHALL treat it as stale otherwise. A stale gate follows the re-gate requirement.

#### Scenario: Concurrent unit is invisible

- **WHEN** unit A is gated while unit B of another package has renamed its ebuild but not committed
- **THEN** A's run sees B's package as it is at `HEAD`

#### Scenario: Earlier committed unit is visible

- **WHEN** unit B committed before unit A's gate starts
- **THEN** A's run sees B's committed ebuild

#### Scenario: A different candidate tree requires a fresh gate

- **WHEN** another commit lands after a unit passes smoke and the latest candidate differs from the smoked candidate on a path the gate could observe
- **THEN** closure is rechecked against the latest candidate
- **AND** if closure passes, the passed gate is stale

#### Scenario: The unit may reuse its gate for the identical tree

- **WHEN** the parent changes but the latest candidate agrees with the smoked candidate on every path the gate could observe, including when another unit committed only unrelated package directories
- **THEN** the unit may proceed after closure is rechecked, without another smoke run

#### Scenario: A resolved provider changed

- **WHEN** another commit lands after unit A passes smoke and it changes an overlay package A's gate resolved as a dependency
- **THEN** closure is rechecked against the latest candidate
- **AND** A's passed gate is stale

#### Scenario: A shared path changed

- **WHEN** another commit lands after unit A passes smoke and it changes a file under `eclass/` or `profiles/`
- **THEN** A's passed gate is stale

#### Scenario: Closure still decides validity

- **WHEN** the latest candidate fails closure validation
- **THEN** the unit is rejected for closure whether or not its gate is stale

### Requirement: Staged distfiles are served to gated runs

Distfiles that the unit built and has not yet published SHALL be staged for its gated runs in a read-only location that holds only that unit's distfiles. When Portage requests a URL under an assets release tag the unit will publish, the fetch SHALL deliver the corresponding staged distfile if present. Portage SHALL verify it against the unit's Manifest as for any fetch.

#### Scenario: Unpublished crates tarball

- **WHEN** the gated ebuild's `SRC_URI` names `https://github.com/<owner>/<assets-repo>/releases/download/hk-2.13.0/hk-2.13.0-crates.tar.xz` and that file is staged
- **THEN** the package step obtains that file without contacting GitHub

#### Scenario: Staged file differs from the Manifest

- **WHEN** a staged file's hashes do not match the unit's Manifest
- **THEN** the run fails in the package step

### Requirement: Unstaged assets URLs fail the fetch

For a URL under the configured assets repository's release download prefix, if its release tag is one the gated unit will publish and the requested asset is absent from staging, the fetch SHALL fail with an error naming the full URL. It SHALL NOT fall back to the network for that URL. All other URLs SHALL use Portage's normal fetch or resume behavior.

#### Scenario: Misnamed asset

- **WHEN** the ebuild names `hk-2.13.0-crate.tar.xz` under the gated unit's unpublished release tag but the unit staged `hk-2.13.0-crates.tar.xz`
- **THEN** the run fails in the package step and its log names the unstaged URL

#### Scenario: Empty staging for a release to be published

- **WHEN** a gate requests an asset under a release tag the unit will publish and the staging area is empty
- **THEN** the fetch fails and names the requested URL without fetching that URL from the network

#### Scenario: Upstream archive

- **WHEN** the ebuild also names an upstream `https://github.com/<upstream>/hk/archive/v2.13.0.tar.gz`
- **THEN** that file is downloaded from the network

#### Scenario: Reuse path fetches the real release

- **WHEN** a reuse-path unit is gated
- **THEN** nothing is staged and its assets distfiles are downloaded from the published release

#### Scenario: Published dependency asset

- **WHEN** Portage requests an overlay dependency's published asset under a different release tag
- **THEN** Portage uses its normal fetch or resume behavior even if the unit staged a file with the same basename

#### Scenario: Unavailable dependency asset

- **WHEN** Portage cannot obtain a required dependency distfile that satisfies its Manifest
- **THEN** the gate fails in the dependencies stage and the diagnostic names the failed URL when available

#### Scenario: Missing asset under a secondary release tag

- **WHEN** an ebuild requests a missing staged asset under the secondary release tag for a newly harvested V8 snapshot that the unit will publish
- **THEN** the fetch fails and names the requested URL without fetching that URL from the network

### Requirement: Gates wait for overlay dependencies updated in the same run

A PV unit's gate SHALL wait while any other package that is selected in this run, still has work in progress, and is named by an atom in the `DEPEND`, `BDEPEND`, `RDEPEND`, `IDEPEND`, or `PDEPEND` of the unit's rewritten ebuild. A prune unit's dependencies are specified by its own requirement. Work in progress means not yet committed, failed, held, or soft-skipped. Only the gate waits; earlier steps SHALL NOT. A waiting unit SHALL NOT hold a package job slot.

#### Scenario: Dependent waits at its gate

- **WHEN** `update codex codex-acp` runs and `codex-acp`'s rewritten ebuild depends on `dev-util/codex`
- **THEN** `codex-acp` may build its crates tarball while `codex` builds
- **AND** `codex-acp`'s gate does not start until `codex` has committed or failed

#### Scenario: Unselected dependency does not wait

- **WHEN** `update codex-acp` runs without `codex` selected
- **THEN** `codex-acp`'s gate does not wait on `codex`

### Requirement: Gate after a dependency's outcome uses HEAD

After a dependency reaches an outcome, the waiting unit's gate SHALL run against the snapshot specified for gated runs. When the dependency committed, the snapshot includes its new ebuild. When the dependency failed or was held, the snapshot includes the version at `HEAD`. The dependent SHALL NOT fail solely because its dependency failed.

#### Scenario: Dependency commits its update

- **WHEN** a selected dependency publishes its assets and commits its updated ebuild before the dependent's gate starts
- **THEN** the dependent sees the committed ebuild and can fetch its published assets using Portage's normal fetch

#### Scenario: Dependency fails its gate

- **WHEN** `codex-0.164.0` fails its gate and `codex-acp-2.7.0` depends on `dev-util/codex` without a version bound
- **THEN** `codex-acp-2.7.0` is gated against `codex-0.163.0` from `HEAD`
- **AND** it can fetch that version's published assets and may pass, publish, and commit

#### Scenario: Version bound on the failed dependency

- **WHEN** `codex-0.164.0` fails its gate and `codex-acp-2.7.0` requires `>=dev-util/codex-0.164.0`
- **THEN** `codex-acp-2.7.0`'s gate fails in its dependencies stage

### Requirement: Dependency cycles fail at the gate

When gate waits between units form a cycle, every unit in the cycle SHALL hard-fail with a message that names every package in the cycle. Units outside the cycle SHALL continue.

#### Scenario: Two-package cycle

- **WHEN** selected `A`'s rewritten ebuild depends on selected `B` and `B`'s depends on `A`
- **THEN** both units hard-fail naming `A` and `B`
- **AND** neither is published or committed

### Requirement: Ebuild not keyworded for the host fails the gate

When a PV unit's PV would be skipped by `smoke` because its `KEYWORDS` lack the host architecture, the gate SHALL fail. The message SHALL name the missing keyword.

#### Scenario: amd64-only package on arm64

- **WHEN** the host is arm64 and `dev-util/codex-0.164.0` has `KEYWORDS="-* ~amd64"`
- **THEN** its gate fails naming `arm64`
- **AND** nothing for that unit is published or committed

### Requirement: Gate failures are final within the command

A failed gated run SHALL NOT be retried in the same `update` command, including when it failed in its dependencies stage, because storage was exhausted, or because its container stopped. A gate that passed and then became stale is not a failed run and follows the re-gate requirement. `update` SHALL NOT estimate or reserve free space for gated builds.

#### Scenario: Mirror timeout in dependencies

- **WHEN** a gated run fails in its dependencies stage because a mirror timed out
- **THEN** the gate fails and no second attempt is made

#### Scenario: Storage exhausted

- **WHEN** a gated run's package step fails because container storage is full
- **THEN** the gate fails and other units continue

#### Scenario: A failed re-gate is final

- **WHEN** a unit's re-gate fails a gated run
- **THEN** the gate fails as for any gate failure and no further attempt is made

#### Scenario: Container removed from outside

- **WHEN** a gated run's container is removed by another program while the run is in progress
- **THEN** the gate fails, no replacement container is started for it, and other units continue

### Requirement: Gate prerequisites are set up only when work exists

When at least one unit needs work, including a prune-only unit, `update` SHALL verify the smoke prerequisites before any overlay mutation or materialize `docker build`. These are Docker 28.0 or newer, the containerd image store, and a host architecture that `smoke-prefix-image` supports. Failure SHALL exit with status `1` naming what is missing. When no unit needs work, `update` SHALL NOT check them, build either smoke image, or take a tree snapshot.

#### Scenario: Old engine with work

- **WHEN** a package needs work and the Docker engine reports version `27.5.1`
- **THEN** `update` exits with status `1` naming `28.0` before mutating any package

#### Scenario: Nothing to do

- **WHEN** no selected package needs work
- **THEN** `update` neither inspects the Docker engine version for smoke nor builds either smoke image

#### Scenario: Unsupported architecture with work

- **WHEN** a package needs work and the host architecture is not supported for prefix
- **THEN** `update` exits with status `1` naming the architecture before mutating any package

### Requirement: Smoke image, snapshot, and probe are ready before the first gate

When at least one unit needs work, including a prune-only unit, `update` SHALL ensure the native smoke image and the prefix image, take one tree snapshot for the command, and run the sandbox probe for each type, as specified by `smoke-image`, `smoke-prefix-image`, `smoke-environment`, and `smoke-prefix-environment`. This MAY overlap materialize image ensure and phase-1 work, and SHALL complete before the first gated run. On failure, units not yet started SHALL NOT start. Units already in progress SHALL hard-fail.

#### Scenario: Probe fails mid-run

- **WHEN** the sandbox probe fails while a GitMv unit has already renamed its ebuild
- **THEN** that unit hard-fails without being committed and no further unit starts
- **AND** the command exits with status `1`

#### Scenario: Cold prefix image

- **WHEN** `update` has work and no prefix image exists
- **THEN** the prefix image is bootstrapped before the first gated run, and no unit is committed if that bootstrap fails

### Requirement: Gate runs use the smoke definitions and environment

Each gated run SHALL use the container environment, checks, extra atoms, keywords, USE settings, network rules, and compile cache that a `smoke` run of the same ebuild, lane, and smoke type would use. The exceptions are the overlay view and fetch behavior this capability specifies.

#### Scenario: Same checks as smoke

- **WHEN** a unit for `dev-util/hk` is gated
- **THEN** its native and prefix runs execute the checks of `dev-util/hk`'s smoke definition

#### Scenario: Prefix gate uses the prefix environment

- **WHEN** a unit's prefix gated run starts
- **THEN** it runs in a container from the prefix image with the prefix compile cache, as a standalone prefix smoke run would

### Requirement: Gate results are reported and logged

The package row SHALL show the gate as its own step. Each gated run's output SHALL be written under the smoke run-log directory for the `update` run id, as for `smoke`. A gate failure SHALL be logged as an error naming the run, its `fail: <stage>` or skip reason, and the log path. The gate error and held entry's detail SHALL include the selected smoke diagnostic when available. Success stdout lines SHALL NOT change.

#### Scenario: Failure names its log

- **WHEN** a gated run of `dev-util/hk-2.13.0` fails in check `version`
- **THEN** the logged error names `fail: check version` and a file under `smoke/logs/<run-id>/`

#### Scenario: Held fetch failure names its URL

- **WHEN** a gated run fails on an unstaged asset and its dependencies log ends with repeated loopback notices
- **THEN** the gate error and the held entry's detail name the failing URL and the dependencies log

#### Scenario: Held check failure names the condition

- **WHEN** a gated registry check fails with an undefined function and then prints a traceback
- **THEN** the gate error and the held entry's detail identify the failed check and the undefined function concisely
- **AND** the check log contains the full traceback

### Requirement: Wait-edge providers are gated before admitting consumers

An overlay wait-edge provider's unit SHALL pass its gate before its signed overlay commit. Withheld consumers SHALL be admitted after that commit, without waiting for the overlay push. A provider whose gate fails is a provider hard-fail as specified by `overlay-apply-waves`.

#### Scenario: bun-bin gate fails

- **WHEN** `dev-lang/bun-bin`'s gate fails and `ralph-tui` is withheld on it
- **THEN** `ralph-tui` hard-fails naming `dev-lang/bun-bin`

#### Scenario: Consumer admitted after commit

- **WHEN** `dev-lang/bun-bin` passes its gate and commits
- **THEN** withheld consumers may be admitted before bun-bin's overlay push completes

### Requirement: One gate covers every distfile a unit publishes

When a unit publishes more than one assets distfile, all of them SHALL be staged for the same gate. This includes a Codex unit that publishes crates and a rusty_v8 snapshot. None of them SHALL be published before that gate passes.

#### Scenario: Codex with a rusty_v8 harvest

- **WHEN** a Codex full-path unit builds `codex-0.164.0-crates.tar.xz` and `rusty-v8-150.5.0-with-submodules.tar.xz`
- **THEN** both are staged for its gate and fetches under their respective release tags obtain the staged files
- **AND** neither publish cycle starts until the gate passes

### Requirement: Independent gates share package slots

Independent gates SHALL be eligible concurrently within the command’s slots. All versions and lanes of one package SHALL remain sequential. An executing gate holds one slot. Preserve per-unit snapshots, dependency settlement, cycle failures, holds, gate-before-publish ordering and per-unit cancellation cleanup.

#### Scenario: Two eligible gates

- **WHEN** two slots are free and unrelated packages reach their gates
- **THEN** both can test concurrently, each against its own snapshot; at one slot only one can run

### Requirement: Prune gates test the retained candidate package

A prune unit SHALL gate its candidate after Manifest and package cache regeneration, before signing. It SHALL plan every retained non-live PV of the pruned package from that candidate using standalone smoke host and lane rules. Each host-runnable planned run SHALL pass; planning failures SHALL fail the gate. Host-keyword skips SHALL be recorded, and zero host-runnable PVs SHALL fail the gate naming the host keyword.

#### Scenario: Exact pin and two ceilings

- **WHEN** a candidate retains an older PV for an exact pin and a newer PV serving two distinct host ceilings
- **THEN** the older PV receives its standalone smoke fallback run and the newer PV runs once per distinct ceiling
- **AND** every runnable run must pass before the prune commit

#### Scenario: No runnable retained PV

- **WHEN** every retained non-live PV lacks the host keyword
- **THEN** the prune gate fails naming the host keyword and the prune unit is held

#### Scenario: Runtime floor exceeds host ceilings

- **WHEN** a retained host-keyworded PV cannot be planned because its floor exceeds every host ceiling
- **THEN** the prune gate fails without treating that PV as a keyword skip

### Requirement: Prune gates wait for retained dependencies

A prune gate SHALL wait on the union of selected in-progress overlay dependencies of its retained PVs being gated, under the existing gate wait, cycle, and execution-slot rules. The gate SHALL refresh and validate the candidate after waiting and use that candidate for all runs.

#### Scenario: Different retained dependencies

- **WHEN** two retained PVs depend respectively on selected packages A and B that are still in progress
- **THEN** the prune gate waits for both outcomes without holding a package execution slot

### Requirement: Prune gate uses the exact deletion candidate

Every prune run SHALL use the same read-only candidate tree of committed parent plus the prune unit's exact ebuild, Manifest, and cache changes, including deletions. Unrelated worktree and index changes SHALL be excluded. Existing closure and stale-gate rules SHALL apply before signing, including the observable-path rule and the re-gate budget. For a prune unit the observable paths are the package's directories, the overlay providers its retained PVs resolved, and the shared paths. Prune SHALL stage and publish no assets.

#### Scenario: Concurrent work is excluded

- **WHEN** another package has uncommitted edits during a prune gate
- **THEN** the gate sees that package at the committed parent and sees the prune deletions

#### Scenario: HEAD changes after the gate

- **WHEN** the latest closure-valid candidate differs from the gated candidate on a path the prune gate could observe
- **THEN** the prune is re-gated once and then follows the hold rule

#### Scenario: HEAD changes only elsewhere

- **WHEN** the latest closure-valid candidate differs from the gated candidate only in package directories the prune gate did not resolve
- **THEN** the prune is signed without another smoke run

### Requirement: A stale gate is re-run once

When a unit's passed gate is stale, the program SHALL gate the unit again, once, against the latest candidate. The unit SHALL wait for dependencies and an execution slot as for its first gate, and the re-gate SHALL replace the first gate's results and logs for that unit. The program SHALL NOT run a third gate. The one re-gate SHALL cover both the check before assets are published and the check before signing: a unit that went stale before publishing and again before signing is held, not gated a third time. A unit whose assets are already published SHALL be re-gated against its published release instead of its staged distfiles. When the re-gated candidate is stale, the unit is held as specified by `held-units`.

#### Scenario: Stale before assets publish

- **WHEN** a unit that must publish assets passes smoke, a resolved provider commits, and the unit has not yet published
- **THEN** the unit is gated again against the latest candidate and signs and publishes if the re-gate passes and is current

#### Scenario: Stale after assets publish

- **WHEN** a unit passed smoke, published its assets, and a resolved provider then commits before signing
- **THEN** the unit is gated again against its published release and signs if the re-gate passes and is current

#### Scenario: Stale again after the re-gate

- **WHEN** a unit's re-gate passes and a resolved provider commits again before signing
- **THEN** the unit is held with reason `stale-gate`
- **AND** no third smoke run starts

#### Scenario: Budget is shared by both checks

- **WHEN** a unit went stale and was re-gated before publishing, and goes stale again after publishing
- **THEN** the unit is held with reason `stale-gate` and the already-published assets are reported

#### Scenario: Re-gate finds a provider outcome

- **WHEN** a re-gate's candidate now names a selected provider that is still in progress
- **THEN** the re-gate waits for that provider's outcome as the first gate would

### Requirement: Observable paths of a smoked unit

The program SHALL compute, for each passed gate, the set of paths the gate could observe: the unit's own package directories and md5-cache entries, the directories and md5-cache entries of every overlay package reached by following the unit's overlay-internal dependencies transitively in the smoked candidate, and every path outside any package directory (`eclass/`, `profiles/`, `licenses/`, `metadata/` other than per-package cache, and root files). A change to any other path SHALL NOT make the gate stale.

#### Scenario: Transitive provider

- **WHEN** unit A's ebuild depends on overlay package B, B's ebuild depends on overlay package C, and C changes in a later commit
- **THEN** A's passed gate is stale

#### Scenario: Unselected consumer

- **WHEN** a later commit changes overlay package D, which depends on A but is not depended on by A
- **THEN** A's passed gate is still valid

#### Scenario: Gentoo-only atom

- **WHEN** a unit's dependencies name only Gentoo-tree packages
- **THEN** a later commit to any other overlay package directory leaves the passed gate valid

### Requirement: Gates cover every smoke type

Every gated run that a PV gate, prune gate, or re-gate plans SHALL be performed as a native run and then as a prefix run. An added languages-off run is native only and runs between them. The prefix run SHALL start only after every native run of the same version and lane has passed. When a native run fails, the prefix run SHALL NOT start and the gate fails. The gate passes only when every native and every prefix run passes. There SHALL be no option that leaves out a type.

#### Scenario: Native fails first

- **WHEN** the native gated run of `dev-util/hk-2.13.0` fails in its package step
- **THEN** no prefix run of `dev-util/hk-2.13.0` starts and the gate fails

#### Scenario: Prefix fails

- **WHEN** the native gated run passes and the prefix gated run fails in check `version`
- **THEN** the gate fails and nothing for that unit is published or committed

#### Scenario: Two ceilings

- **WHEN** a unit's PV serves two distinct lane ceilings
- **THEN** its gate performs four runs, each ceiling's prefix run after that ceiling's native run passes

#### Scenario: One ceiling with language flags

- **WHEN** a unit's PV has language flags and serves one ceiling
- **THEN** its gate performs a native run, a native run with languages off, and a prefix run, each only after the previous one passes

### Requirement: The arm64 build check ends with arm64 smoke tests

Every smoke type SHALL state whether it tests arm64 on an amd64 host. The arm64 build check of `dev-util/opencode` that `bun-deps-assets` specifies SHALL exist only while no smoke type does. While such a type and the build check both exist, `just check` SHALL fail with a message that names the build check as the part to remove.

#### Scenario: Only native and prefix

- **WHEN** the smoke types are native and prefix, and neither tests arm64 on an amd64 host
- **THEN** the arm64 build check runs and `just check` can pass

#### Scenario: A type that tests arm64 is added

- **WHEN** a smoke type that tests arm64 is added and the build check still exists
- **THEN** `just check` fails and says that the arm64 build check of `dev-util/opencode` must be removed

#### Scenario: A type that says nothing about arm64

- **WHEN** a smoke type is added without stating whether it tests arm64
- **THEN** `just check` fails

### Requirement: Prefix-unsupported packages pass the prefix part of the gate

When a package's smoke definition declares it unsupported in prefix, its prefix gated runs SHALL be recorded as `skip: prefix unsupported: <reason>` and SHALL NOT fail the gate. The gate then depends only on its native runs.

#### Scenario: Declared unsupported

- **WHEN** `dev-util/kiro-ide-bin`'s definition declares prefix unsupported and its native gated run passes
- **THEN** its gate passes and the prefix skip with its reason is logged

### Requirement: Gate session closes when its work ends

The command's gate session SHALL close once the package work that uses it has ended, however that work ended: by finishing, by failing, or by an interrupt. This SHALL hold even while the session's setup is still running. An interrupt during setup SHALL stop the setup step and SHALL NOT leave the program waiting on the session.

#### Scenario: Interrupt while the compile cache is prepared

- **WHEN** `update` receives SIGTERM while its gate session is preparing the compile cache
- **THEN** the compile-cache step stops and the gate session closes
- **AND** its tree snapshot is removed unless a second press skipped cleanup
- **AND** units with uncommitted overlay changes are held and the command exits with status 130 within the usual shutdown time

#### Scenario: Interrupt while the snapshot is taken

- **WHEN** the operator presses Ctrl-C while `update` is taking the tree snapshot
- **THEN** the program does not wait for the snapshot to be used, and exits with status 130 after holding units with uncommitted overlay changes
