# project-docs Specification

## Purpose

Process rules for maintaining repository operator, contributor, and agent documentation (`README.md`, `CONTRIBUTING.md`, `AGENTS.md`) in sync with product CLI/config surfaces, quality-gate bootstrap, and agent workflow. Complements `cli-help` (in-binary help) and `git-hooks-quality-gates` (executable quality pipeline) without merging those capabilities.

## Requirements

### Requirement: Document roles for README, CONTRIBUTING, and AGENTS

The repository SHALL maintain three documentation roles as follows:

1. **`README.md`** — operator-facing documentation for product purpose, build and run (without quality-gate bootstrap as the primary path), configuration, and work commands (including a summary of global options and per-command usage at operator depth).
2. **`CONTRIBUTING.md`** — contributor-facing documentation for rules and standards, developer onboarding (quality tools and hooks), and quality workflows (pipeline, day-to-day commands, failure recovery).
3. **`AGENTS.md`** — agent-facing guidance that points at README and CONTRIBUTING for product and quality detail, plus agent-specific process rules. `AGENTS.md` SHALL remain thin and SHALL NOT be required to list every work command or restate the full quality pipeline tables.

#### Scenario: README is the operator home

- **WHEN** an operator needs to configure and run the program
- **THEN** `README.md` documents configuration, build/run, and work commands without requiring OpenSpec or CONTRIBUTING as the primary path

#### Scenario: CONTRIBUTING is the quality-workflow home

- **WHEN** a contributor needs to bootstrap quality tools or pass the project quality gates
- **THEN** `CONTRIBUTING.md` documents bootstrap and the quality pipeline

#### Scenario: AGENTS stays thin

- **WHEN** an AI agent reads `AGENTS.md`
- **THEN** the file directs the agent to README and CONTRIBUTING for detailed product and quality content rather than duplicating full pipeline tables

### Requirement: Update triggers by surface change

When a change alters an operator, contributor, or agent surface, the repository documentation for that surface SHALL be updated according to this trigger matrix:

| Surface change | File(s) that SHALL be updated |
|----------------|-------------------------------|
| Add, remove, or rename a work subcommand; change operator-relevant global options; change config path defaults or config keys; change operator-facing runtime tool requirements; change command usage that operators rely on | `README.md` |
| Change the quality pipeline steps or policy, install-dev-tools / hook bootstrap, tool pin policy, or documented contributor workflows | `CONTRIBUTING.md` |
| Change agent workflow, OpenSpec implementation process for agents, agent anti-patterns, or preferred agent gate commands | `AGENTS.md` |

A change that only alters internal implementation with no change to the surfaces above SHALL NOT be required to update those markdown files solely for documentation policy.

#### Scenario: New work command updates README

- **WHEN** a change adds a new work subcommand to the CLI
- **THEN** `README.md` documents that command (purpose and at least one example invocation) in the same change

#### Scenario: Config key rename updates README

- **WHEN** a change renames or replaces a TOML config key used by operators
- **THEN** `README.md` configuration documentation uses the new key names and does not present the old names as valid

#### Scenario: Quality pipeline change updates CONTRIBUTING

- **WHEN** a change alters the blocking quality pipeline or bootstrap policy
- **THEN** `CONTRIBUTING.md` is updated in the same change to match the new policy

#### Scenario: Internal-only change needs no operator docs update

- **WHEN** a change only refactors internal apply logic without changing CLI commands, global options, config keys, runtime tool requirements, quality gates, or agent process
- **THEN** documentation policy does not require updating `README.md`, `CONTRIBUTING.md`, or `AGENTS.md`

### Requirement: Same-change documentation updates

Required documentation updates for a surface change SHALL land in the same OpenSpec change (and the same implementation delivery) as the surface change. Documentation-only follow-up changes SHALL NOT be used as the sole means of satisfying this capability when the surface change is otherwise ready to archive.

#### Scenario: Docs ship with the product delta

- **WHEN** a change modifies the operator CLI surface and is marked complete for archive
- **THEN** the corresponding `README.md` updates are included in that change

### Requirement: Accuracy bar for operator and contributor docs

Operator and contributor documentation SHALL satisfy all of the following:

1. **No false statements** — documented command names, config keys, default config path behavior, global options, runtime tools, and quality-gate steps that are described MUST match the implemented system and current main OpenSpec capabilities.
2. **Catalog completeness at role depth** — `README.md` SHALL list every current work subcommand and document config keys and path defaults that operators need; `CONTRIBUTING.md` SHALL describe the current blocking quality pipeline and bootstrap sufficiently to reproduce it.
3. **Real examples** — command and config examples shown in those files SHALL use real subcommands, options, and config keys (not invented names).

Operator documentation is NOT required to restate full behavioral detail from product specs (including complete exit-code matrices, soft-skip rules, or apply internals). In-binary help remains the authoritative source for exhaustive flag-level help text; `README.md` MAY summarize.

#### Scenario: Removed command must not remain documented as current

- **WHEN** a work subcommand is removed from the CLI
- **THEN** `README.md` no longer presents that subcommand as an available command

#### Scenario: Examples use real invocations

- **WHEN** `README.md` shows an example invocation for a work command
- **THEN** the subcommand name and any options shown exist on the implemented CLI surface

#### Scenario: Deep product specs not required in README

- **WHEN** product OpenSpec capabilities define detailed per-package apply behavior
- **THEN** documentation policy does not require `README.md` to restate those details for compliance with this capability

### Requirement: Consistency with CLI help surface

Repository operator documentation SHALL not contradict the work-command catalog and global option surface exposed by the program and specified under `cli-help` and the work-command capabilities. When help text and `README.md` both describe the same command or option, they SHALL agree on names and general purpose. Flag-level completeness remains owned by in-binary help (`cli-help`); narrative configuration, prerequisites, and examples remain owned by `README.md`.

#### Scenario: Command catalog names align

- **WHEN** the program’s top-level help lists work commands
- **THEN** every work command named there is also represented in `README.md` command documentation

#### Scenario: Help remains flag authority

- **WHEN** an operator needs exhaustive per-flag help for a subcommand
- **THEN** documentation policy allows relying on `COMMAND --help` without requiring `README.md` to duplicate every flag description

### Requirement: Baseline accuracy when introducing this capability

The change that introduces this capability SHALL establish a baseline where `README.md`, `CONTRIBUTING.md`, and `AGENTS.md` satisfy the document roles and accuracy bar against the then-current CLI, configuration, and quality-gate surfaces. After that baseline is established, ongoing compliance is via the update-trigger and same-change requirements; historical archived changes are not required to be retroactively edited solely for this capability.

#### Scenario: Introducing change includes baseline docs

- **WHEN** the `project-docs` capability is applied and prepared for archive
- **THEN** the three documentation files meet the accuracy bar for the surfaces that exist at that time

#### Scenario: No historical archive rewrite required

- **WHEN** older archived changes predate this capability
- **THEN** this capability does not require reopening those archives to add documentation tasks

### Requirement: README documents gencache and md5-cache tools

`README.md` SHALL document the `gencache` work subcommand (purpose, optional package targets, `--force`, and at least one example), SHALL state that `update` and `gencache` run `egencache` in a container (so they require `docker`, not host `egencache`), and SHALL briefly describe the operator bootstrap/recovery sequence: ensure `cache-formats = md5-dict` in overlay `layout.conf`, run `gencache` for initial cache, use `update` for version bumps, and use `gencache` / `gencache --force` when `update` reports missing or mismatched md5-cache.

#### Scenario: README catalogs gencache

- **WHEN** an operator reads `README.md`
- **THEN** the document describes `gencache` with an example invocation
- **AND** runtime requirements list `docker` for `update` and `gencache` and do not list host `egencache` or `ebuild`

### Requirement: README documents outdated package targets

When documenting the `outdated` command, `README.md` SHALL state that `outdated` accepts zero or more package arguments in the same form as `update` (`category/package` or unambiguous package name), that omitting arguments checks all discovered packages, and SHALL include at least one example with a package target.

#### Scenario: README shows filtered outdated example

- **WHEN** an operator reads the README `outdated` section
- **THEN** the section describes optional package targets and shows an example such as `outdated category/package` or `outdated package`

### Requirement: Document DepsAndAssets operator tools

Project docs SHALL state that `update` of packages that publish Go vendor, npm/Bun deps, or Cargo crates assets may require `go` and/or `npm` and/or `bun` and/or `pycargoebuild` plus a fetcher (`wget` or `aria2c`) as applicable, in addition to existing tools (`xz`, assets path, token). When documenting cargo fetchers, docs SHALL name the PATH executables `wget` and `aria2c` (not bare `aria2` as a substitute executable name) and MAY note that installing package `aria2` (providing `aria2c`) is recommended for faster full-path cargo crate downloads. README (or equivalent operator surface) SHALL mention `DepsAndAssets` ecosystems at a high level without re-hosting full pipeline tables in AGENTS.md. CONTRIBUTING and AGENTS SHALL NOT pin `pycargoebuild` in project-local `.tools/bin` install scripts; operator runtimes remain documented in README only unless CONTRIBUTING already lists go/npm/bun as application runtimes in the same section.

#### Scenario: README lists language tools

- **WHEN** an operator reads runtime-tool documentation for `update`
- **THEN** it names `npm` and `bun` as conditional runtime tools for deps asset packages alongside `go` for vendor packages

#### Scenario: README lists pycargoebuild for cargo

- **WHEN** operator documentation is updated for cargo crates assets
- **THEN** it names `pycargoebuild` and a supported fetcher (`wget` or `aria2c`) as conditional runtime tools for cargo packages

### Requirement: Agent guidance on weeder and library surface

When the package’s weeder roots or cabal exposed-module policy is part of the agent workflow, `AGENTS.md` SHALL state that agents must not reintroduce a blanket weeder `root-modules` list covering the entire library, and must not casually expand `exposed-modules` without need from the executable or tests.

#### Scenario: AGENTS mentions weeder surface policy

- **WHEN** an agent reads `AGENTS.md` after this policy is in force
- **THEN** the file includes guidance against blanket weeder roots and unjustified public module expansion

### Requirement: Contributor documentation of test layout

When the test suite is organized into multiple modules under a standard harness (rather than a single monolithic test Main with only hand-rolled asserts), `CONTRIBUTING.md` SHALL document how to run the full uninstrumented test suite and the quality gate (`just test` and `just check`) and how to select a subset of tests with the documented test recipe's pattern.

#### Scenario: CONTRIBUTING documents test run

- **WHEN** a contributor reads `CONTRIBUTING.md` for quality workflows
- **THEN** the file describes `just test` and `just check` as the uninstrumented suite and the quality gate
- **AND** the file shows how to pass a test pattern to `just test`

### Requirement: Document Stan baseline exclusions

When Stan is configured with severity or category excludes (for example Style, Warning, or Performance), `CONTRIBUTING.md` SHALL document the current baseline intent at contributor depth: which severities or categories are intentionally deferred or enabled, so contributors know what `hk check` / stan is expected to enforce without reverse-engineering `.config/stan.toml` alone.

#### Scenario: CONTRIBUTING mentions Stan baseline

- **WHEN** a contributor reads quality-workflow documentation after Stan baseline tightening
- **THEN** `CONTRIBUTING.md` states which Stan check classes are enforced versus deferred (or points to `.config/stan.toml` with a short summary of the baseline policy)

### Requirement: Document multi-core Cabal build policy

`CONTRIBUTING.md` SHALL document that project Cabal builds use host-CPU package jobs (`jobs: $ncpus` or equivalent) and the GHC jobserver semaphore by default, that a persistent job cap belongs in gitignored `cabal.project.local` so quality-gate builds see it, that the documented just build recipes do not accept extra Cabal flags, and that `./scripts/install-dev-tools` passes equivalent parallel flags because it uses `--ignore-project`.

#### Scenario: CONTRIBUTING describes parallelism defaults

- **WHEN** a contributor reads quality-workflow or bootstrap documentation
- **THEN** `CONTRIBUTING.md` states that Cabal builds default to host-CPU parallelism with the semaphore enabled

#### Scenario: CONTRIBUTING describes overrides and install-dev-tools

- **WHEN** a contributor needs to cap jobs on a memory-constrained machine or understand tool install behavior
- **THEN** `CONTRIBUTING.md` documents `cabal.project.local` as the persistent override, states that just build recipes do not take Cabal flags, and states that install-dev-tools enables parallelism despite ignoring the project file

### Requirement: README documents manager distfiles path and eclean

`README.md` SHALL document:

1. Optional config key `distfiles-path` and global option `--distfiles-path`
2. The default manager distfiles path `${XDG_CACHE_HOME:-$HOME/.cache}/mndz/overlay-manager/distfiles` (or equivalent wording matching implemented resolution)
3. That `update` uses this private DISTDIR for `ebuild … manifest` by default to avoid sticky system `/var/cache/distfiles` ownership clashes
4. The `eclean` work command (purpose: delete the manager distfiles cache; not system Portage distfiles), with at least one example invocation
5. That `eclean` refuses when the effective path is the system Portage DISTDIR

#### Scenario: README catalogs distfiles-path

- **WHEN** an operator reads configuration documentation in `README.md`
- **THEN** the document describes `distfiles-path` and the default XDG cache path

#### Scenario: README catalogs eclean

- **WHEN** an operator reads work commands in `README.md`
- **THEN** the document describes `eclean` with an example invocation and states it does not clean system Portage distfiles

### Requirement: Document Sbcl materialize host tools

When the product supports `DepsAndAssets Sbcl` packages, operator documentation (README and/or CONTRIBUTING as appropriate under project-docs rules) SHALL list the additional host tools required to materialize Autolith-style deps assets (at least `sbcl`, `git`, cargo for vendoring, and the documented qlot/quicklisp bootstrap path), distinct from tools required only for reuse.

#### Scenario: README mentions sbcl materialize tools

- **WHEN** an operator reads the update tools documentation after this capability lands
- **THEN** tools needed for Sbcl/Autolith deps materialize are named among language-specific update requirements

### Requirement: README documents update free-space behavior and TMPDIR

When the product performs free-space feasibility checks for `update`, `README.md` SHALL document at operator depth:

1. That `update` checks free space on the effective temp root (`TMPDIR` or system default) and the manager distfiles path before heavy concurrent mutation.
2. That free-space estimates cover only packages that **need work** and heavy units, using prior Manifest/GitHub asset sizes with **reuse vs full-path** classification, ecosystem factors for full path, and a fixed safety margin—not a full-path estimate for every inventory package on bare `update`.
3. That `update` plans which packages need work (using the check cache when enabled) before the free-space gate and conditional assets/language tool requirements that depend on needs-work.
4. Remediation: free space, set `TMPDIR` to roomier storage (for example under `$HOME`), and lower `--jobs`.
5. That mid-materialize ENOSPC is a failure mode the gate is intended to prevent when free space is already insufficient for the planned concurrent work.
6. That heavy product temporary work is nested under `$TMPDIR/mndz/overlay-manager/<run-id>/` (or the process default temp root when `TMPDIR` is unset), with per-unit trees; successful units are cleaned immediately; hard-fail retains the failing unit tree and names its path in the error; a fully successful run removes the run root and empty parent brand directories; residuals after crashes or hard-fails may be removed manually by the operator.
7. That when `update` will `docker build` the materialize image, it also checks free space on the Docker data-root (BuildKit cache) and, when Docker stores image layers in containerd on a distinct filesystem, that containerd data-root; that those directories are discovered from Docker/containerd configuration rather than a hardcoded `/var/lib/docker`; that insufficient space names the probed path(s), role (image layers versus build cache), and free versus need; and that the overlay tree bind-mounted into the build is not part of that image-storage check.

#### Scenario: Operator finds TMPDIR guidance in README

- **WHEN** an operator reads `README.md` after this capability ships
- **THEN** the documentation describes `TMPDIR`, free-space remediation, needs-work-scoped estimates, and the product temporary workspace layout and retention behavior for `update` without requiring OpenSpec as the primary path

#### Scenario: README mentions plan before free-space gate

- **WHEN** an operator reads the `update` free-space documentation
- **THEN** the text indicates that free-space checks apply to packages that need work after planning, not every package in the overlay inventory

#### Scenario: Operator finds image-build storage probe in README

- **WHEN** an operator reads the `update` free-space or materialize image documentation
- **THEN** the text states that a materialize `docker build` is gated on probed Docker/containerd storage
- **AND** it does not describe `/var/lib/docker` as the only image-storage path

### Requirement: README run-id example is PATH-safe

When `README.md` documents the product temporary workspace layout under `$TMPDIR/mndz/overlay-manager/<run-id>/`, it SHALL include at least one example run-id in ISO 8601 **basic** form with numeric offset and no `:` (for example `20260810T154207-0700-4242.a8f3`). It SHALL NOT present the extended colon form (`2026-08-10T15:42:07-07:00-…`) as the on-disk run-id example.

#### Scenario: Operator sees a colon-free run-id example

- **WHEN** an operator reads the temporary workspace layout in `README.md`
- **THEN** any concrete run-id example is PATH-safe ISO 8601 basic and does not contain `:`

### Requirement: README documents check cache config and refresh

Operator documentation in `README.md` SHALL document the optional `check-cache-ttl` config key (human duration, default five minutes, zero disables), the default XDG location pattern for check-cache files under `…/mndz/overlay-manager/check-cache/`, and the `--refresh` flag on both `outdated` and `update` for forcing live check or plan work. Examples SHALL use the real key and flag names.

#### Scenario: README names check-cache-ttl

- **WHEN** an operator reads configuration documentation in `README.md`
- **THEN** `check-cache-ttl` is documented with default and disable-via-zero behavior

#### Scenario: README names refresh on both commands

- **WHEN** an operator reads `outdated` and `update` usage in `README.md`
- **THEN** both commands document `--refresh`

### Requirement: README documents Docker full-path materialize and config mode

`README.md` SHALL document at operator depth:

1. That `update` of DepsAndAssets packages that need **full-path** materialize requires `docker` on `PATH` and a product Gentoo materialize image (host CPU architecture), and does not require host `go` / `npm` / `bun` / `sbcl` / `pycargoebuild` for that path.
2. That reuse of existing assets releases does not require Docker or those language tools.
3. That GPG-signed commits, SSH `git push`, the GitHub token, and the assets worktree stay on the host, while `ebuild … manifest` and `egencache` run in the Portage tools container (from the materialize image family) against the bind-mounted overlay, and that the container receives no GitHub token, GPG agent, or SSH agent.
4. That `update` **ensures** the default materialize image when full-path work needs it (generate and `docker build` if the current image does not satisfy those floors); that GitMv/reuse may proceed while ensure runs; that Bun in the image comes from overlay `dev-lang/bun-bin::mndz`; that qlot in the image (when SBCL is installed) comes from overlay `dev-lisp/qlot::mndz` rather than a live Quicklisp installer fetch; that `node-gyp` in the image (when bun or node is installed) comes from overlay `dev-build/node-gyp::mndz`; that metadata lives under the XDG cache `…/mndz/overlay-manager/materialize/` (`image.json`); that `MNDZ_MATERIALIZE_IMAGE` uses an existing tag and is not built or deleted by the CLI; that a manual `docker build` of an in-repo Dockerfile is **not** a required prerequisite of `update`; that the git tree SHALL NOT ship `docker/materialize/` (recipe or pointer) as operator documentation; that ensure’s generated recipe uses an official Gentoo `stage3` glibc OpenRC flavor for the host CPU architecture, pinned by digest and rechecked for a newer digest every `materialize-base-check-interval`; and that a host architecture with no such official flavor hard-fails ensure (no host language-toolchain fallback).
5. That work commands hard-fail when the overlay-manager TOML is not exactly mode `0600` or its mode cannot be read, without changing token resolution.
6. That the generated image installs language toolchains via Portage: prefers a Gentoo `-bin` package when one can meet the floor, accepts testing KEYWORDS per atom (`~arch`, `::gentoo` or `::mndz`) when the floor is not stable-visible, does not set whole-image `ACCEPT_KEYWORDS` to `~arch`, and reuses local binpkgs across image rebuilds.
7. That image Portage DISTDIR, PKGDIR, and binhost fetch caches live in Docker BuildKit (not under XDG `…/mndz/overlay-manager/` except `image.json` / the last Dockerfile); that a successful default-tag `docker build` runs `eclean-pkg --deep` and `eclean-dist --deep` after toolchain install so those caches keep exact installed versions; that `docker builder prune` wipes them (ensure does not run it); that sizes appear in the ensure build log; and that moving a warm cache to another machine means copying `image.json` together with the docker image, not copying a host directory of binpkgs.

#### Scenario: Operator finds Docker in the runtime table

- **WHEN** an operator reads `README.md` runtime requirements
- **THEN** the documentation lists `docker` for full-path `update` of vendor/deps/crates packages and does not claim host `go`/`npm`/`bun` are required for that path
- **AND** the image tool list names overlay qlot (not a wget of Quicklisp) when describing SBCL/Autolith materialize tools
- **AND** the image tool list names overlay `node-gyp` when describing Bun or npm materialize tools

#### Scenario: Operator finds config mode warning

- **WHEN** an operator reads `README.md` configuration documentation
- **THEN** the documentation states that a config file not mode `0600` is a hard failure

#### Scenario: Operator finds auto-ensure not a manual docker build recipe

- **WHEN** an operator reads `README.md` materialize image documentation
- **THEN** the text describes `update` ensuring the image for full-path work
- **AND** it does not present a manual `docker build -f docker/materialize/Dockerfile` as the required setup step before `update`

#### Scenario: Operator does not find an in-repo materialize recipe directory

- **WHEN** an operator inspects the repository for a materialize Docker recipe
- **THEN** there is no `docker/materialize/` directory (Dockerfile or pointer README)
- **AND** `README.md` is the operator documentation for image ensure

#### Scenario: Operator finds OpenRC stage3 and unsupported-arch hard-fail

- **WHEN** an operator reads `README.md` materialize image documentation
- **THEN** the text states that ensure uses an official Gentoo OpenRC stage3 for the host CPU architecture
- **AND** that a host architecture without such an image hard-fails (host `go`/`npm`/`bun` are not used instead)

#### Scenario: Operator finds Portage -bin and per-atom testing keywords

- **WHEN** an operator reads `README.md` materialize image documentation
- **THEN** the text states that toolchains come from Portage `-bin` when available
- **AND** that testing toolchain versions are accepted per package, not by setting the whole image to `~arch`
- **AND** that image rebuilds reuse locally built binpkgs

#### Scenario: Operator finds BuildKit Portage caches and prune

- **WHEN** an operator reads `README.md` materialize image documentation
- **THEN** the text states that DISTDIR, PKGDIR, and binhost caches live in Docker BuildKit, not as XDG binpkg trees
- **AND** that a successful image build prunes those caches to installed versions with Gentoo `eclean --deep`
- **AND** that `docker builder prune` wipes them
- **AND** that a cache-only copy is not a migrate path (copy `image.json` and the docker image, or accept a cold compile)

### Requirement: README documents live materialize container names

`README.md` SHALL document at operator depth that during full-path DepsAndAssets materialize the program keeps a named Docker container for that unit (name prefixed `mndz-mat-`, including run id, category, package, and PV) so `docker stats` / `docker exec` can target it **while the unit runs**, and that the container is removed when the unit ends (`--rm` / `docker rm`). The text SHALL NOT tell operators to drop `--rm` or keep failed containers for debugging; retained unit `work/` on hard-fail remains the investigation artifact as specified by `temp-workspace`.

#### Scenario: Operator finds named session guidance

- **WHEN** an operator reads `README.md` materialize image or `update` documentation
- **THEN** the text states that a running full-path unit has a `mndz-mat-…` container visible to `docker ps` / `docker stats`
- **AND** that the container is removed when that unit finishes

### Requirement: README documents overlay apply order and blocked-on

When overlay wait-edges affect `update` and `outdated` operator-visible behavior, `README.md` SHALL document at operator depth:

1. Untargeted `update` plans Bun consumers against the selected bun-bin remote when bun-bin needs work, and applies those consumers after bun-bin’s signed overlay commit without a disk re-plan.
2. `outdated`, when the ceiling provider is in the check set and GitMv-outdated and the consumer plan would change, prints the consumer versions that untargeted `update` would apply, and does not describe those lines as blocked on the provider. When that provider is left out of the check and the plan would change, `outdated` prints those versions and one `category/package:` line with the same refuse text `update` uses. A hypothetical plan with no version gap and nothing to delete prints no consumer line. `outdated` still exits successfully.
3. `update` of only the consumer while that overlay provider is stale and plan-delta holds (or the provider latest cannot be fetched) hard-fails the consumer and names the provider; it does not silently apply under the old ceiling or pull the provider into the selection.
4. `outdated` prints `PV -> removed` for a `DepsAndAssets` version that `update` of that package alone would delete, and does not print that line when another on-disk ebuild still requires the version.

#### Scenario: Operator finds same-run bun-bin then ralph in README

- **WHEN** an operator reads `README.md` `update` documentation
- **THEN** the text describes overlay runtime apply order and refuse-when-provider-omitted without requiring OpenSpec as the primary path

#### Scenario: Operator finds the outdated preview in README

- **WHEN** an operator reads `README.md` `outdated` documentation
- **THEN** the text describes the hypothetical-plan preview when bun-bin is included and GitMv-outdated
- **AND** the text describes the refuse line when bun-bin is left out
- **AND** the text describes `PV -> removed` lines

### Requirement: README documents overlay atom closure

`README.md` SHALL document at operator depth that:

1. After each `update` overlay commit, retained overlay ebuilds’ dependencies on other overlay packages remain satisfiable (no consumer ebuild naming a provider PV the tree no longer has).
2. `DepsAndAssets` prune of a provider will not drop a PV that a remaining consumer ebuild still requires.
3. GitMv will not rename away the only PV that still satisfies a remaining consumer pin.
4. `update PACKAGE` of a consumer whose to-be-written ebuild is unsatisfied, while that overlay provider is unselected, hard-fails the consumer and names the provider; it does not pull the provider into the selection.

This is distinct from overlay wait-edges (`overlay-apply-waves`): Bun consumers still wait on bun-bin for ceilings; Cargo packages do not gain a ceiling wait-edge on `dev-util/usage`.

#### Scenario: Operator finds atom-closed overlay commits in README

- **WHEN** an operator reads `README.md` `update` documentation
- **THEN** the text states that overlay commits stay closed under overlay-internal dependency atoms and that prune will not drop a provider PV a remaining consumer ebuild still names
- **AND** it does not claim hk or mise are withheld on usage as a runtime-lane wait-edge

### Requirement: README documents overlay dirty preflight and bun-bin-before-ensure

`README.md` SHALL document at operator depth that:

1. `update` hard-fails when selected overlay package directories, or overlay atoms the materialize image will emerge (`dev-lang/bun-bin` when the image installs overlay bun-bin, `dev-lisp/qlot` when the image installs overlay qlot, `dev-build/node-gyp` when the image installs overlay node-gyp), are dirty vs git HEAD (including untracked and deleted ebuilds), and that the operator must restore or finish that tree.
2. Untargeted `update` plans Bun consumers against the selected bun-bin remote when bun-bin needs work, and applies those consumers after bun-bin’s signed overlay commit without a disk re-plan.
3. When the materialize image will emerge overlay bun-bin, `update` regenerates bun-bin Manifest (and package cache) before `docker build`; bun-bin’s signed commit happens after that ensure attempt when ensure ran.
4. When the materialize image will emerge overlay qlot, `update` regenerates qlot Manifest (and package cache) before that `docker build` if qlot needs GitMv work; qlot’s signed overlay commit is not delayed for ensure; Autolith is not withheld on qlot.
5. When the materialize image will emerge overlay node-gyp, `update` regenerates node-gyp Manifest (and package cache) before that `docker build` if node-gyp needs overlay file work; node-gyp’s signed overlay commit is not delayed for ensure; opencode and ralph-tui are not withheld on node-gyp.
6. `update PACKAGE` while bun-bin is unselected still refuses on plan-delta / fail-closed as already specified.

#### Scenario: Operator finds dirty overlay refuse

- **WHEN** an operator reads `README.md` `update` documentation
- **THEN** the text states that a dirty overlay bun-bin, qlot, or node-gyp (when the image will emerge that atom) or selected package dir causes `update` to exit `1` before mutate or image build

#### Scenario: Operator finds bun-bin Manifest before docker

- **WHEN** an operator reads `README.md` materialize / `update` documentation
- **THEN** the text states that overlay bun-bin Manifest regeneration happens before a bun-layer image build
- **AND** it does not claim Bun consumers are re-planned from disk after bun-bin commits in the same run

### Requirement: CONTRIBUTING documents hk fix index behavior

When `CONTRIBUTING.md` documents `hk fix` as the format entrypoint, it SHALL state at contributor depth that `hk fix` formats in place and does not stage files, and that pre-commit may restage already-staged files it formatted so the commit contains the formatted version.

#### Scenario: Contributor finds hk fix does not git add

- **WHEN** a contributor reads quality-workflow documentation for `hk fix`
- **THEN** the text states that `hk fix` does not add formatted files to the git index

### Requirement: README documents encrypted github-token and derived assets repo

Operator-facing `README.md` SHALL document:

1. Work command `github-token` (interactive store, `--force` to replace).
2. That `github-token` in the TOML is a `mndz1.` ciphertext envelope, not a live PAT, and that a plaintext value hard-fails every command that loads config until the operator runs `github-token --force`.
3. That the persisted token MUST be a fine-grained PAT (`github_pat_`) limited to the assets GitHub repository with Contents: write (Metadata: read comes with that grant).
4. That GitHub always includes read-only access to public repositories on a fine-grained PAT, so `github-token` SHALL still accept a PAT when the operator owns other public repositories. Only-select repositories is operator guidance; the setter does not fail the probe because other owned repositories exist.
5. Token resolution order: `GITHUB_TOKEN`, then `GH_TOKEN`, then decrypted config envelope; environment use logs a warning (and an extra warning when the env value is not `github_pat_`).
6. That GitHub Releases and assets `SRC_URI` use `{owner}/{repo}` from `assets-path` `origin` on `github.com`, not a hardcoded GitHub owner or repository name.

#### Scenario: README names github-token command

- **WHEN** an operator reads `README.md` for configuration and work commands
- **THEN** the file documents `github-token`, `--force`, encrypted `github-token` in the TOML, and the fine-grained PAT requirement

#### Scenario: README names origin-derived assets repo

- **WHEN** an operator reads how assets releases are published
- **THEN** README states that the GitHub repository is taken from `assets-path` `origin`

#### Scenario: README names public-repo read vs setter probe

- **WHEN** an operator reads how to create the GitHub PAT for `github-token`
- **THEN** README states that GitHub’s always-on public-repository read does not fail the setter, and that Only-select plus Contents: write on the assets origin is operator guidance rather than an extra-repository API check

### Requirement: README documents GitHub fetch auth, health, and rate-limit fail

Operator-facing `README.md` SHALL document, at operator depth:

1. That `outdated` and `update` use a GitHub token for live `api.github.com` version fetch when a token is available (`GITHUB_TOKEN`, then `GH_TOKEN`, then decrypted config `github-token`).
2. That an encrypted config envelope causes a wrap-password prompt when this run will call `api.github.com`, and that unattended `outdated` / `update` MUST set `GITHUB_TOKEN` or `GH_TOKEN` rather than relying on TTY decrypt.
3. That live unauthenticated GitHub fetch is allowed when no token is configured, is limited to 60 requests per hour per IP, and logs a warning.
4. That GitHub health (Statuspage API Requests, Git Operations before assets push, and `/rate_limit`) runs before live GitHub work, and that remaining `0`, HTTP 401, or API outage hard-fails the command with exit `1`.
5. That `gencache` does not use this GitHub health gate.
6. That `outdated` does not prompt when every `api.github.com` read for the run is a valid check-cache hit, including when a cached plan still needs work, and that `update` still prompts when it will look up or publish an assets release.

#### Scenario: README names unattended env token for outdated

- **WHEN** an operator reads how to run `outdated` without a controlling TTY
- **THEN** README states that `GITHUB_TOKEN` or `GH_TOKEN` must be set when a config envelope would otherwise need decrypt for live GitHub fetch

#### Scenario: README names rate-limit hard-fail

- **WHEN** an operator reads GitHub token or `outdated` / `update` usage
- **THEN** README states that GitHub rate-limit exhaustion and rejected tokens exit `1` rather than only warning per package

#### Scenario: README names the outdated cache-hit skip

- **WHEN** an operator reads how `outdated` and `update` use the encrypted `github-token`
- **THEN** README states that a full `outdated` check-cache hit does not prompt, including when the cached plan still needs work
- **AND** README states that `update` still prompts when it will look up or publish an assets release

### Requirement: README names the Uv ecosystem

`README.md` SHALL name `Uv` among `DepsAndAssets` ecosystems. It SHALL state that full-path Uv packing runs in the materialize image, which provides Python, uv, and Rust. It SHALL NOT add a host `uv` binary to the operator runtime-tool list solely for that packing.

#### Scenario: README mentions Uv

- **WHEN** an operator reads the `DepsAndAssets` ecosystem summary
- **THEN** it names `Uv` and states that full-path packing uses the materialize image
- **AND** the operator runtime-tool list does not gain a host `uv` binary for that packing

### Requirement: README names the Pdm ecosystem

`README.md` SHALL name `Pdm` among `DepsAndAssets` ecosystems. It SHALL state that full-path Pdm packing runs in the materialize image, which provides Python and pdm. It SHALL NOT add a host `pdm` binary to the operator runtime-tool list solely for that packing.

#### Scenario: README mentions Pdm

- **WHEN** an operator reads the `DepsAndAssets` ecosystem summary
- **THEN** it names `Pdm` and states that full-path packing uses the materialize image
- **AND** the operator runtime-tool list does not gain a host `pdm` binary for that packing

### Requirement: README documents the exclude flag

`README.md` SHALL document `--exclude` on `outdated`, `update`, `gencache`, and `smoke` as a repeatable whitespace-separated list of package tokens, subtracted from the positional targets or from the whole inventory when none are given. It SHALL explain shell quoting for multiple tokens and show a quoted multi-token example. Each of those sections SHALL include an example. The `update` section SHALL state that a non-empty removal logs one warning and that an empty selection is an error.

#### Scenario: README shows exclude on each selecting command

- **WHEN** an operator reads the `outdated`, `update`, `gencache`, and `smoke` sections of `README.md`
- **THEN** each section documents `--exclude` and shows an example invocation
- **AND** the README shows a quoted whitespace-separated list

#### Scenario: README states the warning and the empty-selection error

- **WHEN** an operator reads the `README.md` `update` section
- **THEN** the text states that a non-empty removal logs one warning
- **AND** the text states that an empty selection is an error

### Requirement: README documents an excluded provider

`README.md` SHALL state that `update` does not pull an excluded package back into the selection. It SHALL state that an excluded `dev-lang/bun-bin` stays an unselected ceiling provider, and that a dirty ensure-emerge atom is still checked when the materialize recipe will emerge it.

#### Scenario: README states an excluded provider stays out

- **WHEN** an operator reads the `README.md` `update` documentation
- **THEN** the text states that `--exclude dev-lang/bun-bin` does not add bun-bin back into the selection
- **AND** the text states that a dirty ensure-emerge atom is still checked when the recipe will emerge it

### Requirement: README documents run metrics

`README.md` SHALL document at operator depth: that `outdated`, `update`, `gencache`, and `eclean` record run metrics by default; the location `${XDG_STATE_HOME:-$HOME/.local/state}/mndz/overlay-manager/metrics/<run-id>-<command>/`; that runs are kept and never pruned; that GNU `/usr/bin/time` is required unless `--no-metrics` is given; and that `--no-metrics` logs a warning.

#### Scenario: Operator learns how to opt out

- **WHEN** an operator without GNU time reads `README.md`
- **THEN** it states that `/usr/bin/time` is required for work commands and that `--no-metrics` disables recording

#### Scenario: Operator finds run data

- **WHEN** an operator wants to inspect a past run
- **THEN** `README.md` names the metrics directory pattern and the `run.jsonl` file

### Requirement: CONTRIBUTING documents build identity

`CONTRIBUTING.md` SHALL document at contributor depth that binaries embed build identity for run metrics: that the build flavor comes from `scripts/with-flavor` and is `unknown` for builds outside it, that the git revision and dirty flag are captured at compile time and can be stale when a build is reported up to date, and that run headers carry the executable SHA-256 to detect that.

#### Scenario: Contributor sees a stale revision

- **WHEN** a contributor sees two runs with the same `git_rev` but different `exe_sha256`
- **THEN** `CONTRIBUTING.md` explains why the revision label can be stale

### Requirement: README documents the managed Gentoo tree

`README.md` SHALL document that the program keeps its own Gentoo tree under the XDG cache (`…/mndz/overlay-manager/gentoo`) instead of reading the host's, that it comes from the Gentoo git mirror verified with host `gpg` against the Gentoo repository-mirror key, and that a sync targets the newest mirror commit the binhost has caught up with.

#### Scenario: Operator finds the managed tree

- **WHEN** an operator reads `README.md` cache documentation
- **THEN** it names the managed tree path and its git and gpg verification
- **AND** it states that the host's Gentoo tree and Portage tools are not used

### Requirement: README documents tree and base freshness settings

`README.md` SHALL document config keys `gentoo-tree-max-age` (default `6h`) and `materialize-base-check-interval` (default `3d`), that `--refresh` also syncs the tree, which commands sync, and that an existing tree is kept with a warning when the mirror or binhost is unreachable.

#### Scenario: Operator finds the freshness keys

- **WHEN** an operator reads `README.md` configuration documentation
- **THEN** it lists both keys with their defaults and the offline behavior

### Requirement: README runtime table matches host requirements

`README.md` runtime requirements SHALL state: `list` needs neither Portage, GPG, nor Docker; `outdated` needs `git` and `gpg` (for the tree) but not Portage or Docker; `update` and `gencache` need `git`, `gpg`, and `docker` but not host `ebuild`, `egencache`, or `portageq`; the first `update` or `gencache` on a host with no image builds a base-only image; and `smoke` needs `git`, `gpg`, and Docker Engine 28.0 or newer with the containerd image store, builds its own images on first use, and needs a supported host architecture for the prefix type.

#### Scenario: Operator reads outdated requirements

- **WHEN** an operator reads the README runtime requirements for `outdated`
- **THEN** it lists `git` and `gpg` and does not list Portage or Docker

#### Scenario: Operator reads smoke requirements

- **WHEN** an operator reads the README runtime requirements for `smoke`
- **THEN** it lists `git`, `gpg`, and `docker`, the minimum Docker Engine version, and the containerd image store
- **AND** it states the prefix type's architecture requirement

### Requirement: README documents the smoke command

`README.md` SHALL have a `smoke` section that documents: `PACKAGE...` targets and `--exclude` with an example; that every on-disk version of one package is tested sequentially in a fresh container; the result line and exit status; that `--jobs` sets concurrent packages and `--make-jobs` sets build parallelism; and that the worktree is tested as it is, including uncommitted changes.

#### Scenario: Operator reads the smoke section

- **WHEN** an operator reads the `smoke` section of `README.md`
- **THEN** it shows an invocation with a package target and one with `--exclude`
- **AND** it states that the exit status is `1` when any run fails

### Requirement: README documents the smoke environment

`README.md` SHALL state that smoke containers hold `SYS_ADMIN` so Portage's sandboxes stay on, that the smoke image is separate from the materialize image, the image tag, the volume names `mndz-smoke-binpkgs` and `mndz-smoke-distfiles` and that removing them is manual, the per-run tree snapshot image, and where run logs are written and how many are kept.

#### Scenario: Operator looks for the volumes

- **WHEN** an operator wants to reclaim smoke disk space
- **THEN** the README names both volumes and states that the manager does not prune them

### Requirement: README documents the smoke compile cache

`README.md` SHALL document the `mndz-smoke-compile-cache` volume and its per-package layout, which caches it holds, `--no-compile-cache`, `--reset-compile-cache`, the `smoke-compile-cache-max-size` config key and its default, the 30-day and free-space cleanup rules, and that removing the whole volume is manual.

#### Scenario: Operator wants to reclaim the space

- **WHEN** an operator reads the smoke environment section of `README.md`
- **THEN** it names `mndz-smoke-compile-cache`, the size budget key, and how to reset one package's cache

### Requirement: README records the Go trim workaround as fragile

`README.md` SHALL state that the Go build cache relies on an undocumented `go` command internal to stop Go's own trimming, that a Go release may stop honoring it, that `smoke` warns when its check finds that, and that builds still succeed when it happens.

#### Scenario: Trim check warning

- **WHEN** an operator sees the warning that Go cache trimming is not suppressed
- **THEN** the README explains what it means and that only cache reuse is affected

### Requirement: README documents gated publishing

`README.md` SHALL document, in its `update` section:

- that each update is smoke-tested in both the native and prefix types before any publish or commit, and that there is no opt-out;
- that a prefix run starts only after the matching native run passes;
- the per-unit order from build to overlay push;
- that unpublished distfiles are served to the gate by a fetch shim;
- the prerequisites, Docker 28 or newer, the containerd image store, and a supported architecture for prefix, which apply whenever work exists;
- `--no-compile-cache`.

#### Scenario: Operator reads why update takes longer

- **WHEN** an operator reads the `update` section of `README.md`
- **THEN** it explains that each update runs a native and a prefix smoke run per lane ceiling before publishing

### Requirement: README documents overlay push and sync requirements

`README.md` SHALL state that `update` pushes the overlay after each unit's commit. It SHALL state that the overlay and assets branches must have an upstream and be in sync with it before a run that has work, and how to recover when they are not. It SHALL state that an overlay push failure keeps the commit and stops further publishing, and that `ssh-identity` is needed whenever work exists.

#### Scenario: Refused run

- **WHEN** an operator's `update` is refused because the overlay is ahead of its upstream
- **THEN** the README tells them to push or reconcile the branch and run `update` again

### Requirement: README documents held entries

`README.md` SHALL document when a unit is held, the held entry location and contents, how to inspect or re-apply a held patch by hand, and that held entries are never removed by the program or by `eclean`.

#### Scenario: Operator inspects a failed update

- **WHEN** an operator reads the README after a gate failure
- **THEN** it names the `held/` directory and shows how to apply the held patch with `git apply`

### Requirement: Document package slots and tool limits

Operator documentation and release notes SHALL describe immediate command-specific flag semantics, defaults, example invocations, reservations across waits and runtime smoke disk exposure.

#### Scenario: Operator updates an existing script

- **WHEN** an operator needs serial smoke packages with four make workers
- **THEN** the documented command uses `--jobs 1 --make-jobs 4 smoke`

### Requirement: Contributor documentation of test temp isolation

`CONTRIBUTING.md` SHALL document in its Tests section that a test run uses its own temporary directory as the process temp root, that the directory is removed when the run ends, and that a test run therefore leaves no run roots in the contributor's real temp root.

#### Scenario: CONTRIBUTING states where a test run keeps its temp files

- **WHEN** a contributor reads the Tests section of `CONTRIBUTING.md`
- **THEN** the section states that the suite sets `TMPDIR` to a directory of its own for the run
- **AND** the section states that the directory is removed when the run ends

#### Scenario: CONTRIBUTING sets the expectation for a killed run

- **WHEN** a contributor reads the Tests section of `CONTRIBUTING.md` to understand leftover files after a test process was killed without cleanup
- **THEN** the section states that such a run can leave behind its own single directory and nothing else

### Requirement: README documents count config keys

`README.md` SHALL document the optional config keys `jobs`, `net-jobs`, `make-jobs` and `xz-threads` in its config keys table (positive integers, same meaning as the options), and SHALL state the precedence of command-line option over config key over derived default and that a key for a count that does not apply to the running command is ignored. The global options table SHALL point to the config keys.

#### Scenario: Keys and precedence documented

- **WHEN** an operator reads the README configuration section
- **THEN** it lists the four keys with their option equivalents
- **AND** it states that the option overrides the key and that inapplicable keys are ignored

### Requirement: README documents the prefix smoke type

`README.md` SHALL document:
- `--type native|prefix|all` and the `[native]`/`[prefix]` result labels;
- what the prefix type checks: a RAP Gentoo Prefix on CentOS 7;
- the prefix image tag, its bootstrap and refresh layers, and that the first build takes hours;
- `--reset-prefix-image`, prefix-unsupported skips, and the supported architectures;
- `mndz-smoke-prefix-binpkgs` and the retired `mndz-smoke-prefix-compile-cache`;
- the stale bootstrap pin warning.

#### Scenario: Operator sees the stale-pin warning

- **WHEN** an operator reads `README.md` after seeing the stale bootstrap pin warning
- **THEN** it explains that the warning does not fail commands and that bumping the pin is a contributor change

#### Scenario: Operator reads prefix image cost

- **WHEN** an operator reads the prefix section of `README.md`
- **THEN** it states that the first prefix image build takes several hours and when the bootstrap is rebuilt

### Requirement: README documents the smoke image refresh interval

`README.md` SHALL document the config key `smoke-image-refresh-interval`, its default of seven days, and that it refreshes both the native smoke image and the prefix image's refresh layer without re-running the prefix bootstrap.

#### Scenario: Operator finds the refresh key

- **WHEN** an operator reads `README.md` configuration documentation
- **THEN** it lists `smoke-image-refresh-interval` with its default and what it refreshes

### Requirement: CONTRIBUTING documents prefix bootstrap bumps

`CONTRIBUTING.md` SHALL document how the pinned `bootstrap-prefix.sh` is bumped:
- each bump is its own OpenSpec change;
- `scripts/bump-prefix-bootstrap` fetches and pins the script and checks the local patches;
- the bump reviews upstream's diff against each patch's stated cause;
- one validation bootstrap and its verification must pass;
- where the patches and pins live.

#### Scenario: Contributor bumps the pin

- **WHEN** a contributor reads `CONTRIBUTING.md` to bump the prefix bootstrap
- **THEN** it names `scripts/bump-prefix-bootstrap`, the patch check, and the validation run

### Requirement: README documents the session agents

`README.md` SHALL document the GPG and SSH session agents in one section, covering:
- one passphrase prompt per run, with the key staying unlocked for the whole run;
- agents that stop with the run however it ends, including a closed terminal;
- how a hangup stops `update` (held units, `hangup.log`, `nohup`);
- the repeating alert for a prompt that opens mid-run.

#### Scenario: Operator checks what closing the terminal does

- **WHEN** an operator reads the session-agent section of `README.md`
- **THEN** it states that closing the terminal stops both session agents and holds the units in flight
- **AND** it states that a run started under `nohup` keeps running

#### Scenario: Operator checks how often to expect a prompt

- **WHEN** an operator reads the session-agent section of `README.md`
- **THEN** it states that the GPG passphrase is asked for once per run
- **AND** it describes the bell and desktop notification for a prompt that opens after package work started

### Requirement: README documents stopping update

`README.md` SHALL document what the first, second and third Ctrl-C, SIGTERM or hangup each do during `update`'s package work, and that the three share one count. It SHALL also cover the stop notice, the panel's stopping state and the waiting-on report. It SHALL state that only the third press can leave overlay changes in place, which the next run's dirty preflight then names. The held-units text SHALL link to this description rather than repeat it.

#### Scenario: Operator wonders whether to press Ctrl-C again

- **WHEN** an operator reads `README.md` after pressing Ctrl-C once during `update`
- **THEN** it states that a second press skips cleanup but still holds the units in flight
- **AND** it states that a third press quits at once and may leave overlay changes in place

### Requirement: README documents shutdown in run metrics

The run-metrics section of `README.md` SHALL name the `interrupt` event and the `shutdown` field of `run_end` with its values.

#### Scenario: Operator reads an abandoned run's metrics

- **WHEN** an operator reads the run-metrics section of `README.md`
- **THEN** it names the `interrupt` event and the `shutdown` values `complete`, `skipped-cleanup` and `abandoned`

### Requirement: README documents the shared compile cache layout

`README.md` SHALL document that both smoke types use `mndz-smoke-compile-cache`, which parts of a package's cache are shared and which are per type, the prefix's private fallback, that `--reset-compile-cache` resets both types, the layout version and that older builds must not use a converted volume, that `mndz-smoke-prefix-compile-cache` is retired, and that prefix builds use the profile's compiler flags once.

#### Scenario: Operator upgrades from per-type volumes

- **WHEN** an operator reads `README.md` after the first command emptied the compile cache for the new layout
- **THEN** it explains that every package cache starts empty once, that older builds must not be run against the volume, and that `mndz-smoke-prefix-compile-cache` can be removed

#### Scenario: Operator sees the fallback warning

- **WHEN** an operator reads `README.md` after a command warned that prefix runs use private Go and Rust results
- **THEN** it explains what the shared results need from the host and that runs still pass or fail as before

### Requirement: README documents run outcomes and failure reasons

The run-metrics section of `README.md` SHALL list the `outcome` values of `run_end` with their meanings, and SHALL describe `reason`, the `log` event with its `level` values, and the redaction and length limit of recorded messages. It SHALL state that these outcome meanings hold from `schema` 3 on and that in older runs `completed` can also mean a non-zero exit. It SHALL state that only runs with `schema` 3 or lower can have `slot.wait` spans of kind `work`.

#### Scenario: Operator looks up why a past run failed

- **WHEN** an operator reads the run-metrics section of `README.md` to diagnose a failed run
- **THEN** it says that `run_end` carries the `reason`, and that `log` events carry each error and warning

#### Scenario: Operator compares old and new runs

- **WHEN** an operator compares outcomes across `schema` 2 and later runs
- **THEN** the section says how the meaning of `completed` differs between them

#### Scenario: Operator compares slot waits of old and new runs

- **WHEN** an operator finds `slot.wait` spans of kind `work` in an old run and none in a new one
- **THEN** the section says that they end with `schema` 4 and that the limit they measured is gone

### Requirement: README documents rebuild and upstream tag messages

`README.md` SHALL have a `rebuild` section that says when to use it, that it needs named `DepsAndAssets` packages, which versions it selects, that it publishes a new ebuild and assets revision, and that running it accepts the new source. The `outdated` and `update` sections SHALL explain the messages for versions without a full release and for moved tags, including the 24-hour limit.

#### Scenario: Operator sees a moved-tag warning

- **WHEN** an operator reads the README after a moved-tag warning
- **THEN** it explains the warning and shows `rebuild` with an example package

#### Scenario: Operator expects a version that is not offered

- **WHEN** an operator knows of a newer tag that `outdated` does not list
- **THEN** the README says that a full GitHub release is required and how to see the info message

### Requirement: README documents overlapping commands and leftovers

`README.md` SHALL state that commands may overlap and that a command never removes the containers or tree snapshots of another live one. It SHALL state how leftovers are recognised and that each removal is logged as a warning. It SHALL warn that binaries built before owner start times were recorded can still remove the containers of newer ones.

#### Scenario: Operator runs smoke during an update

- **WHEN** an operator reads `README.md` to learn whether `smoke` can run during `update`
- **THEN** it says that this is safe, and that older copies of the binary must be rebuilt or deleted first

### Requirement: README documents container failures

`README.md` SHALL describe the `container` stage and hold reason, how they differ from a package failure, the `held.json` versions that carry the reason, the 60-second wait for an unconfirmed removal and its effect on the rest of an `update`, and the `sweep` metrics event.

#### Scenario: Operator reads a container failure

- **WHEN** a unit is held with reason `container` and the operator reads `README.md`
- **THEN** it explains that the container failed or was stopped, not the package, and that running the package's update again is the next step

### Requirement: README documents languages-off runs

`README.md` SHALL state, in the `smoke` section, which ebuilds get a run with languages off, that it is the native tilde run or an added native run, and how the run is labeled. The gate description SHALL mention the run. The craft app description SHALL state that a catalog named by a build script is kept when its flag is off.

#### Scenario: Operator sees the label

- **WHEN** an operator looks up `(languages off)` from a failed gate in `README.md`
- **THEN** the `smoke` section explains what that run builds and why it exists

### Requirement: CONTRIBUTING documents how Haskell calls C

`CONTRIBUTING.md` SHALL say which kind of binding to use for a C function with fixed arguments, a function with variable arguments, a constant, and a struct. It SHALL say that a constant defined in a C header is taken from that header and not typed in.

#### Scenario: Contributor binds a variadic function

- **WHEN** a contributor needs to call `ioctl` and reads the rule
- **THEN** it names the kind of binding to use for the call and for its request constant

#### Scenario: Contributor needs a struct field

- **WHEN** a contributor needs a value that a C function writes into a struct and reads the rule
- **THEN** it tells them to read the layout from the header in a small bindings-only module

### Requirement: CONTRIBUTING restricts C sources

`CONTRIBUTING.md` SHALL say that the repository has no C sources and that adding one needs a recorded design decision. It SHALL say that a directory added for C sources must also become an input of the reused quality results.

#### Scenario: Contributor considers a C helper

- **WHEN** a contributor plans to add a C file and reads the rule
- **THEN** it tells them to record why a Haskell binding is not enough before adding the file

### Requirement: CONTRIBUTING documents the compiler warning policy

`CONTRIBUTING.md` SHALL state which build flavors fail on compiler warnings and which only print them, which warnings are enabled, and that the C code generated for bindings is covered. It SHALL say that a warning is fixed and not suppressed, and that lint rejects per-file compiler options. It SHALL say that changing the enabled warnings needs a clean release build, because modules that are already built are not checked again.

#### Scenario: Contributor meets a warning failure

- **WHEN** a contributor's `just check` fails on a compiler warning and they read the failure table in `CONTRIBUTING.md`
- **THEN** it tells them to fix the code, and names `just build-release` as the way to reproduce the failure

#### Scenario: Contributor enables another warning

- **WHEN** a contributor adds a warning flag and reads the policy
- **THEN** it tells them to run `just clean release` before trusting the next release build

### Requirement: AGENTS tells agents to fix compiler warnings

`AGENTS.md` SHALL tell agents to fix compiler warnings in the code. It SHALL forbid turning a warning off, with a pragma or with a build option, unless the user explicitly decides to. It SHALL point to `CONTRIBUTING.md` for the policy and SHALL NOT repeat the list of enabled warnings.

#### Scenario: Agent hits a warning in the gate

- **WHEN** an agent's change fails the build step on a compiler warning and the agent consults `AGENTS.md`
- **THEN** it is told to fix the code and not to suppress the warning

### Requirement: README documents request retries and failing hosts

`README.md` SHALL state that failed reads are retried, how many attempts are made and over what time, and that HTTP 403, 404 and 429 are not retried. It SHALL explain the warning that names a failing host and that such a failure comes from the host or the connection to it. It SHALL state that a package whose upstream files could not be fetched is left unchanged, and that a rerun requests only the files that are not stored yet.

#### Scenario: Operator sees many HTTP 503 errors

- **WHEN** an operator reads the README after a run that ended with a failing-host warning
- **THEN** it says what the warning means and to run the command again later
- **AND** it says that the files fetched so far are kept

### Requirement: README documents recovery from a failed publication

`README.md` SHALL describe what the program does after a failed release creation or upload: the check, the one repeated upload, and the removal of the release and its tag. It SHALL state that running `update` for the package again reuses checksums that are already committed. It SHALL explain how to delete a leftover tag that names another commit.

#### Scenario: Operator reruns after a failed upload

- **WHEN** an operator reads the README about a `publish` hold
- **THEN** it says that `update` can be run again for that package without first repairing the assets repository, unless the error names a leftover tag or a release whose deletion was not confirmed

#### Scenario: Operator reads the held record

- **WHEN** an operator reads the description of `held.json`
- **THEN** it names the schema version that added the tag's cleanup outcome

### Requirement: README documents unreadable versions

The `outdated` section of `README.md` SHALL explain the warning about a version whose runtime requirement cannot be read, with an example. It SHALL say that older versions are still offered, that `-v` lists every such version, and that a package fails unchanged when the version is already in the overlay. The run metrics section SHALL describe the `unreadable_version` event and its counter.

#### Scenario: Operator sees the warning

- **WHEN** an operator reads the README after a warning that a version was skipped because its requirement could not be read
- **THEN** it explains what was skipped, what is offered instead, and how to list every skipped version

#### Scenario: Operator sees the failure

- **WHEN** a package fails because the requirement of an overlay version cannot be read
- **THEN** the README explains why nothing was changed

### Requirement: CONTRIBUTING documents the coverage floors

`CONTRIBUTING.md` SHALL name the coverage floor file and state what it holds, which checks the coverage step makes, and what each failure asks for. It SHALL state that floors are raised by hand, that raising a floor or removing an entry needs no special decision, and that lowering a floor, adding an entry, or relaxing a check does. It SHALL state that a pattern run and the optimized coverage command do not check the floors.

#### Scenario: Contributor meets a coverage failure

- **WHEN** a contributor's `just check` fails on a coverage check and they read the failure table in `CONTRIBUTING.md`
- **THEN** it tells them to add tests, names `just coverage` as the way to reproduce the failure, and names the HTML report

#### Scenario: Two changes raise the same floor

- **WHEN** two open changes both raise the same floor and the second one meets a merge conflict
- **THEN** the documentation tells the contributor to keep the higher value and rerun `just coverage`

### Requirement: AGENTS protects the coverage floors

`AGENTS.md` SHALL tell agents to meet the coverage floors with tests. It SHALL forbid lowering a floor, adding an exception, an excluded module or an unscored module, or relaxing a coverage check, unless the user explicitly decides to. It SHALL allow raising a floor and removing an entry when the gate asks for it. It SHALL point to `CONTRIBUTING.md` for the details and SHALL NOT repeat the floor values.

#### Scenario: Agent falls below a floor

- **WHEN** an agent's change fails the coverage step on a floor and the agent consults `AGENTS.md`
- **THEN** it is told to add tests, and not to edit the floor file in the loosening direction without the user's decision

#### Scenario: Agent is asked to raise a floor

- **WHEN** the coverage step fails because coverage outgrew a floor
- **THEN** `AGENTS.md` lets the agent set the suggested value in the same change

### Requirement: README documents where upstream files are read from

`README.md` SHALL state, next to the GitHub token documentation, that `outdated`, `update` and `rebuild` read the files that state a version's runtime requirement from `api.github.com` with a token and from `raw.githubusercontent.com` without one. It SHALL give the approximate number of API calls of a first run and of a later run, compared with the hourly limit, and say that reaching the limit ends the command with exit status `1`.

#### Scenario: Operator wonders about the API quota

- **WHEN** an operator reads the README before a first run
- **THEN** it says roughly how many API calls that run makes and what happens when the quota runs out

### Requirement: README documents stored upstream files

`README.md` SHALL document the directory of stored upstream files, that files are kept by commit and never removed by the program, and that the directory can be deleted at any time at the cost of fetching the files again. It SHALL state that `--refresh` and `check-cache-ttl` do not affect them, and what the warning about an unusable store means.

#### Scenario: Operator frees disk space

- **WHEN** an operator looks for directories that can be deleted to free space
- **THEN** the README says that this one can be deleted and what that costs

#### Scenario: Operator uses refresh

- **WHEN** an operator reads what `--refresh` does
- **THEN** the README says that files stored by commit are still used, and why that cannot hide a new version

### Requirement: README documents upstream file metrics

The run metrics section of `README.md` SHALL describe the `upstream_file` event with its fields and results, and the counters `upstream_files.fetched` and `upstream_files.reused`.

#### Scenario: Operator checks whether a run reused files

- **WHEN** an operator wants to know why a run made many requests
- **THEN** the README names the counters and the event that show which files were fetched

### Requirement: README documents leftover versions

`README.md` SHALL state which versions of a package without release channels stay in the overlay, that `update` removes the others as its last step after smoke testing the versions that stay, and that a run which selects only another package leaves them. It SHALL show the `PV -> removed` line that `outdated` and `update` print, and SHALL say that removing an ebuild uninstalls nothing.

#### Scenario: Operator sees a removal line

- **WHEN** `outdated` prints `dev-lang/bun-bin 1.3.14 -> removed` and the operator reads the `outdated` and `update` sections of `README.md`
- **THEN** the text explains why the version is listed, when `update` removes it, and what keeps a version in the overlay

### Requirement: README documents ebuild architectures

`README.md` SHALL state that an ebuild names only architectures on which its default dependencies exist, that the manager refuses a USE flag on an architecture where it cannot work, and that a change to either is published as a new revision. It SHALL show the line that `outdated` and `update` print for it and explain its parts. It SHALL also show the warning for a version that waits for an architecture, and say that it is not an error.

#### Scenario: Operator sees a dropped architecture

- **WHEN** `outdated` prints `app-office/gridcraft 0.20.0 -> 0.20.0-r1 (drops s390, sparc: no media-libs/vulkan-loader)` and the operator reads the `outdated` section of `README.md`
- **THEN** the text explains why the architectures go, and what brings them back

### Requirement: README documents unreadable overlay packages

`README.md` SHALL state, with an example error, that an overlay file or package directory that cannot be read fails only the packages that need it in `outdated`, `update` and `rebuild`, and that an unreadable category directory stops every command that reads the overlay. It SHALL state what `list`, `gencache` and `smoke` do.

#### Scenario: Operator sees the error

- **WHEN** `outdated` logs an error about an ebuild that it cannot open and the operator reads the `outdated` section of `README.md`
- **THEN** the text explains which packages were still checked, why the exit status is `1`, and what to repair

### Requirement: README documents the exit status of outdated

The `outdated` section of `README.md` SHALL state that the command exits with status `1` when a selected package failed, for example because of a failed download, that the results of the other packages are printed all the same, and which messages keep status `0`.

#### Scenario: Operator writes a script

- **WHEN** an operator wants to call `outdated` from a script and reads its section of `README.md`
- **THEN** the text says that available updates give status `0`, and that status `1` can come with valid lines on standard output

### Requirement: README documents which packages the dirty preflight covers

The `update` section of `README.md` SHALL state that the dirty preflight leaves out a selected package whose planning failed, that it covers the tools an existing image already has when the run needs the image, and that it covers `dev-lang/bun-bin` when a selected Bun package needs work, even without an image.

#### Scenario: Operator updates a Bun package

- **WHEN** `update dev-util/opencode` stops because of an uncommitted edit of `dev-lang/bun-bin` and the operator reads the `update` section of `README.md`
- **THEN** the text explains why a package that was not selected stops the run, and what to do

### Requirement: CONTRIBUTING documents the limit on test-only code

`CONTRIBUTING.md` SHALL state the limit on library code that only tests reach, what forms a group, how length is counted, and what the check cannot see. It SHALL explain the three ways out of a failure and when each one fits. It SHALL state that raising the limit or exempting code needs an explicit decision, and that calling the code from the program only to pass the check is not a fix.

#### Scenario: Contributor meets a test-only code failure

- **WHEN** a contributor's `just check` fails on test-only code and they read the failure table in `CONTRIBUTING.md`
- **THEN** it tells them to move the tests to the real code or to delete the group, and names `just weeder` as the way to reproduce the failure

#### Scenario: Contributor writes a test helper

- **WHEN** a contributor needs a helper of 30 lines that only tests use
- **THEN** the documentation tells them to put it under `test/` and not under `src/`

### Requirement: AGENTS protects the limit on test-only code

`AGENTS.md` SHALL tell agents to resolve a test-only code failure by testing the real code, by deleting the unused code, or by moving a test helper to `test/`. It SHALL forbid raising the limit, exempting code, or calling the code from the program only to pass, unless the user explicitly decides to. It SHALL point to `CONTRIBUTING.md` for the details and SHALL NOT repeat the limit.

#### Scenario: Agent fails the check

- **WHEN** an agent's change fails the test-only code step and the agent consults `AGENTS.md`
- **THEN** it is told to change the tests or delete the code, and not to change the check
