# update-apply Specification

## Purpose

Package policy (hardcoded source + technique), applying updates (`GitMvAndManifest` and `DepsAndAssets`), dirty checks, assets publish coordination, and creating isolated GPG-signed commits in the overlay work tree.

## Requirements

### Requirement: Package policy model

The program SHALL model a package policy that binds a package key `category/package` to an update source and an update technique. The technique SHALL be one of: `GitMvAndManifest`; `DepsAndAssets` with an ecosystem specification (`Go` with optional go.mod subdirectory, `Npm`, `Bun`, `Cargo` with optional lock/package subdirectories, `Sbcl`, `Uv` with an optional lock subdirectory, or `Pdm` with an optional lock subdirectory); or `Unsupported` with a human-readable reason. Policy lookup SHALL use a hardcoded map only. There SHALL NOT be a separate legacy Go-only technique alternative outside `DepsAndAssets`. This capability is the **canonical** home for the full hardcoded package set and techniques; other ecosystem specs SHALL NOT restate a partial policy map as authoritative.

#### Scenario: Supported GitMv technique entry

- **WHEN** policy is looked up for a package configured as `GitMvAndManifest` with a GitHub source
- **THEN** apply logic receives both the source (for version fetch) and the `GitMvAndManifest` technique

#### Scenario: Supported DepsAndAssets Go technique entry

- **WHEN** policy is looked up for a package configured as `DepsAndAssets` with ecosystem `Go` and a go.mod subdirectory option
- **THEN** apply logic receives both the source and the `DepsAndAssets` technique including the Go subdirectory option

#### Scenario: Supported DepsAndAssets Npm technique entry

- **WHEN** policy is looked up for a package configured as `DepsAndAssets Npm`
- **THEN** apply logic receives the `DepsAndAssets` technique with ecosystem `Npm`

#### Scenario: Supported DepsAndAssets Cargo technique entry

- **WHEN** policy is looked up for a package configured as `DepsAndAssets Cargo`
- **THEN** apply logic receives the `DepsAndAssets` technique with ecosystem `Cargo`

#### Scenario: Supported DepsAndAssets Uv technique entry

- **WHEN** policy is looked up for a package configured as `DepsAndAssets Uv` with no lock subdirectory
- **THEN** apply logic receives the `DepsAndAssets` technique with ecosystem `Uv` and the root lock path

#### Scenario: Supported DepsAndAssets Pdm technique entry

- **WHEN** policy is looked up for a package configured as `DepsAndAssets Pdm` with no lock subdirectory
- **THEN** apply logic receives the `DepsAndAssets` technique with ecosystem `Pdm` and the root lock path

#### Scenario: Unsupported technique entry

- **WHEN** policy is looked up for a package configured as `Unsupported` with reason text
- **THEN** apply logic can soft-skip without attempting rename or manifest regeneration

### Requirement: Hardcoded policy covers known overlay packages

The hardcoded policy map SHALL include an entry for every package known to ship in the mndz overlay that this manager automates, each with both a source and a technique. At minimum:

- `dev-lang/bun-bin`, `dev-lang/deno-bin`, `dev-util/grok-build-bin`, and `dev-util/grok-bot-bin` SHALL use `GitMvAndManifest`
- `net-analyzer/witen-warden-bin` SHALL use `GitMvAndManifest` with Http source `https://www.witenlabs.com/api/releases/warden/version`
- `dev-lisp/qlot` SHALL use `GitMvAndManifest` with GitHub source `fukamachi/qlot` and an empty tag prefix
- `dev-build/node-gyp` SHALL use `DepsAndAssets Npm` with npm source `node-gyp`
- `dev-db/dolt` (go.mod subdir `go`), `dev-util/beads` (root), `dev-util/crush` (root), `dev-db/badger` (root), and `dev-util/gastown` (root) SHALL use `DepsAndAssets` with ecosystem `Go` and their existing GitHub sources (`dolthub/dolt`, `gastownhall/beads`, `charmbracelet/crush`, `dgraph-io/badger`, `gastownhall/gastown` with tag prefix `v`)
- `net-analyzer/caddy-analyzer` SHALL use `DepsAndAssets` with ecosystem `Go`, repository-root `go.mod`, GitHub source `lenny-ts/caddy-analyzer`, tag prefix `v`, and runtime-lane architectures restricted to `amd64`, `arm`, and `arm64`
- `dev-util/openspec` SHALL use `DepsAndAssets Npm` with its npm source
- `dev-util/ralph-tui` and `dev-util/opencode` SHALL use `DepsAndAssets Bun` with GitHub sources (`subsy/ralph-tui`, `anomalyco/opencode`, tag prefix `v`)
- `dev-util/hk`, `dev-util/mise`, and `dev-util/usage` SHALL use `DepsAndAssets Cargo` with GitHub sources (`jdx` / respective repos / tag prefix `v`); `usage` SHALL use package subdirectory `cli` when required for package metadata
- `media-gfx/photocraft` SHALL use `DepsAndAssets` with ecosystem `Cargo`, provenance `CargoGitTag`, repository-root lock, package subdirectory `apps/photocraft`, GitHub source `storytold/photocraft`, tag prefix `v`, and runtime-lane architectures restricted to `amd64`, `x86`, `arm`, `arm64`, `ppc64`, `loong`, `riscv`, `sparc`, and `s390`
- `app-office/deckcraft`, `app-office/designcraft`, `app-office/gridcraft`, `app-office/wordcraft`, `app-text/pdfcraft`, `media-gfx/cadcraft`, `media-gfx/figcraft`, `media-gfx/lightcraft`, `media-gfx/vectorcraft`, `media-sound/soundcraft`, `media-video/effectcraft`, and `media-video/filmcraft` SHALL each use `DepsAndAssets` with ecosystem `Cargo`, provenance `CargoGitTag`, repository-root lock, package subdirectory `apps/<package-name>`, GitHub source `storytold/<package-name>`, tag prefix `v`, and runtime-lane architectures restricted to `amd64`, `x86`, `arm`, `arm64`, `ppc64`, `loong`, `riscv`, `sparc`, and `s390`
- `media-fonts/craft-fonts` SHALL use `Unsupported` with a reason that `storytold/craft-fonts` publishes no comparable numeric tag, and GitHub source `storytold/craft-fonts` with tag prefix `v`
- `dev-util/autolith` SHALL use `DepsAndAssets Sbcl` with GitHub source `luciusmagn/autolith` and tag prefix `v`

The map SHALL NOT include `dev-util/opencode-bin`. No package known solely for cargo CRATES list regeneration SHALL remain `Unsupported` for that reason alone. `dev-lisp/qlot` SHALL NOT be an overlay wait-edge provider for Autolith or other packages. `dev-build/node-gyp` SHALL NOT be an overlay wait-edge provider for opencode, ralph-tui, or other packages. `dev-util/grok-bot-bin` SHALL NOT be an overlay wait-edge provider and SHALL NOT be emerged by the materialize image. `net-analyzer/witen-warden-bin` SHALL NOT be an overlay wait-edge provider and SHALL NOT be emerged by the materialize image. `dev-util/gastown` SHALL NOT be an overlay wait-edge provider and SHALL NOT be emerged by the materialize image.

`net-analyzer/caddy-analyzer` SHALL NOT be an overlay wait-edge provider and SHALL NOT be emerged by the materialize image.

`media-gfx/photocraft` SHALL NOT be an overlay wait-edge provider and SHALL NOT be emerged by the materialize image.
Each Storytold craft app and `media-fonts/craft-fonts` SHALL NOT be an overlay wait-edge provider and SHALL NOT be emerged by the materialize image.

#### Scenario: Simple binary package is GitMvAndManifest

- **WHEN** policy is resolved for `dev-util/grok-build-bin`
- **THEN** the technique is `GitMvAndManifest`

#### Scenario: Grok Bot is GitMvAndManifest

- **WHEN** policy is resolved for `dev-util/grok-bot-bin`
- **THEN** the technique is `GitMvAndManifest`

#### Scenario: Warden is GitMvAndManifest

- **WHEN** policy is resolved for `net-analyzer/witen-warden-bin`
- **THEN** the technique is `GitMvAndManifest`
- **AND** the source is Http `https://www.witenlabs.com/api/releases/warden/version`

#### Scenario: Go package is DepsAndAssets Go

- **WHEN** policy is resolved for `dev-util/beads`
- **THEN** the technique is `DepsAndAssets` with ecosystem `Go`

#### Scenario: badger is DepsAndAssets Go

- **WHEN** policy is resolved for `dev-db/badger`
- **THEN** the technique is `DepsAndAssets` with ecosystem `Go`
- **AND** the source is GitHub `dgraph-io` / `badger` with tag prefix `v`

#### Scenario: gastown is DepsAndAssets Go

- **WHEN** policy is resolved for `dev-util/gastown`
- **THEN** the technique is `DepsAndAssets` with ecosystem `Go` and no go.mod subdirectory
- **AND** the source is GitHub `gastownhall` / `gastown` with tag prefix `v`

#### Scenario: openspec is DepsAndAssets Npm

- **WHEN** policy is resolved for `dev-util/openspec`
- **THEN** the technique is `DepsAndAssets Npm`

#### Scenario: node-gyp is DepsAndAssets Npm

- **WHEN** policy is resolved for `dev-build/node-gyp`
- **THEN** the technique is `DepsAndAssets Npm`
- **AND** the source is npm `node-gyp`

#### Scenario: opencode is DepsAndAssets Bun

- **WHEN** policy is resolved for `dev-util/opencode`
- **THEN** the technique is `DepsAndAssets Bun`
- **AND** the source is GitHub `anomalyco/opencode` with tag prefix `v`

#### Scenario: mise is DepsAndAssets Cargo

- **WHEN** policy is resolved for `dev-util/mise`
- **THEN** the technique is `DepsAndAssets Cargo`

#### Scenario: usage package subdir

- **WHEN** policy is resolved for `dev-util/usage`
- **THEN** the technique is `DepsAndAssets Cargo` with package subdirectory `cli`

#### Scenario: autolith is DepsAndAssets Sbcl

- **WHEN** policy is resolved for `dev-util/autolith`
- **THEN** the technique is `DepsAndAssets Sbcl` and the source is GitHub `luciusmagn/autolith` with tag prefix `v`

#### Scenario: opencode-bin is absent

- **WHEN** policy is resolved for `dev-util/opencode-bin`
- **THEN** no policy entry is returned (unconfigured)

#### Scenario: qlot is GitMvAndManifest

- **WHEN** policy is resolved for `dev-lisp/qlot`
- **THEN** the technique is `GitMvAndManifest`
- **AND** the source is GitHub `fukamachi/qlot` with an empty tag prefix

#### Scenario: Caddy analyzer follows the Go update path

- **WHEN** policy is resolved for `net-analyzer/caddy-analyzer`
- **THEN** the technique is `DepsAndAssets` Go with no go.mod subdirectory
- **AND** the source is GitHub `lenny-ts/caddy-analyzer` with tag prefix `v`
- **AND** runtime lanes consider only `amd64`, `arm`, and `arm64` from the discovered Go runtime arches
- **AND** when each of those arches has a lane target, planned KEYWORDS are `-* ~amd64 ~arm ~arm64`
- **AND** an allowlisted arch with no lane target is omitted from planned KEYWORDS
- **AND** the package does not become a materialize-image dependency or an overlay wait-edge provider

#### Scenario: Caddy analyzer target does not select a version

- **WHEN** `outdated` or `update` selects `net-analyzer/caddy-analyzer`, or the unambiguous bare name `caddy-analyzer`
- **THEN** both tokens resolve to the same inventory key using existing target rules
- **AND** target PVs are selected from comparable upstream tags and the permitted Go runtime lanes
- **AND** the commands do not interpret a supplied version as a CLI version pin

#### Scenario: Photocraft follows the Cargo update path

- **WHEN** policy is resolved for `media-gfx/photocraft`
- **THEN** the technique is `DepsAndAssets` Cargo with provenance `CargoGitTag`, no lock subdirectory, and package subdirectory `apps/photocraft`
- **AND** the source is GitHub `storytold/photocraft` with tag prefix `v`
- **AND** runtime lanes consider only `amd64`, `x86`, `arm`, `arm64`, `ppc64`, `loong`, `riscv`, `sparc`, and `s390`
- **AND** when each of those arches has a lane target, planned KEYWORDS are `-* ~amd64 ~x86 ~arm ~arm64 ~ppc64 ~loong ~riscv ~sparc ~s390`
- **AND** an allowlisted arch with no lane target is omitted from planned KEYWORDS
- **AND** `ppc` and `mips` are absent from planned KEYWORDS
- **AND** the package does not become a materialize-image dependency or an overlay wait-edge provider

#### Scenario: Photocraft target does not select a version

- **WHEN** `outdated` or `update` selects `media-gfx/photocraft`, or the unambiguous bare name `photocraft`
- **THEN** both tokens resolve to the same inventory key using existing target rules
- **AND** target PVs are selected from comparable upstream tags and the permitted Cargo runtime lanes
- **AND** the commands do not interpret a supplied version as a CLI version pin

#### Scenario: Storytold craft apps follow the Cargo update path

- **WHEN** policy is resolved for `app-office/deckcraft`, `app-office/designcraft`, `app-office/gridcraft`, `app-office/wordcraft`, `app-text/pdfcraft`, `media-gfx/cadcraft`, `media-gfx/figcraft`, `media-gfx/lightcraft`, `media-gfx/vectorcraft`, `media-sound/soundcraft`, `media-video/effectcraft`, or `media-video/filmcraft`
- **THEN** the technique is `DepsAndAssets` Cargo with provenance `CargoGitTag`, no lock subdirectory, and package subdirectory `apps/<package-name>`
- **AND** the source is GitHub `storytold/<package-name>` with tag prefix `v`
- **AND** runtime lanes consider only `amd64`, `x86`, `arm`, `arm64`, `ppc64`, `loong`, `riscv`, `sparc`, and `s390`
- **AND** when each of those arches has a lane target, planned KEYWORDS are `-* ~amd64 ~x86 ~arm ~arm64 ~ppc64 ~loong ~riscv ~sparc ~s390`
- **AND** an allowlisted arch with no lane target is omitted from planned KEYWORDS
- **AND** `ppc` and `mips` are absent from planned KEYWORDS
- **AND** the package does not become a materialize-image dependency or an overlay wait-edge provider

#### Scenario: A craft app target does not select a version

- **WHEN** `outdated` or `update` selects `app-office/deckcraft`, or the unambiguous bare name `deckcraft`
- **THEN** both tokens resolve to the same inventory key using existing target rules
- **AND** target PVs are selected from comparable upstream tags and the permitted Cargo runtime lanes
- **AND** the commands do not interpret a supplied version as a CLI version pin

#### Scenario: craft-fonts is Unsupported

- **WHEN** policy is resolved for `media-fonts/craft-fonts`
- **THEN** the technique is `Unsupported` and the reason says `storytold/craft-fonts` publishes no comparable numeric tag
- **AND** the source is GitHub `storytold/craft-fonts` with tag prefix `v`
- **AND** the package does not become a materialize-image dependency or an overlay wait-edge provider

#### Scenario: craft-fonts update soft-skips

- **WHEN** `update` selects `media-fonts/craft-fonts` or the unambiguous bare name `craft-fonts`
- **THEN** the package is soft-skipped with a reason that names the unsupported technique
- **AND** no ebuild rewrite or assets publish runs for it

### Requirement: Preserve Autolith template body on Sbcl apply

When applying a `DepsAndAssets Sbcl` update, the program SHALL preserve the donor template body outside the rewritten assets parameters, SBCL atom, KEYWORDS, and PV filename. Parameterizing the deps assets URL with `${PV}` SHALL preserve non-assets `SRC_URI` companions and `FILESDIR` and `PATCHES` references.

#### Scenario: Template survives PV bump

- **WHEN** apply updates autolith from `0.17.2` to `0.18.0` using the seed ebuild as donor
- **THEN** the new ebuild still contains the seed’s private layout, identity stamping, network-install disablement, core build steps, and `IUSE` and `RESTRICT` test gating
- **AND** the deps assets URL uses `${PV}` for `0.18.0`

#### Scenario: Repaired revision remains the donor for a later PV

- **WHEN** Sbcl apply rewrites a revised Autolith ebuild for a newer upstream PV
- **THEN** the candidate retains the tracked install selection, staged runtime validation, provenance logic, wrapper recovery configuration, and any references used to install the offline bootstrap stub or package helpers
- **AND** the existing version-dependent fields use the candidate PV

### Requirement: Overlay ceiling-provider GitMv commit after ensure when ensure ran

When `update` **will ensure** a materialize image in this run (at least one classified full-path unit will mutate, as specified by `ensure-materialize-image`) and the overlay wait-edge provider `dev-lang/bun-bin` is selected and needs GitMv work, the program SHALL complete bun-bin rename, `ebuild … manifest`, and package `egencache` as specified for `GitMvAndManifest`, SHALL run bun-bin's smoke gate before the image's `docker build` when the recipe emerges overlay bun-bin, and SHALL **delay** that unit’s signed overlay commit until ensure **finishes** (success or fail) and bun-bin's smoke gate has passed. After both, the program SHALL create that signed overlay commit (GPG as already specified) before treating bun-bin as apply success, then admit withheld consumers. If ensure is **not** running in this run, bun-bin SHALL commit immediately after its gate passes as specified for other GitMv packages. A failed ensure SHALL NOT skip the bun-bin overlay commit when bun-bin file work and its gate succeeded. A failed bun-bin gate SHALL prevent the commit regardless of ensure.

Other GitMv packages SHALL keep commit-on-unit-success. The program SHALL NOT defer all overlay commits until every selected package has finished apply work.

#### Scenario: bun-bin commits after docker when ensure ran

- **WHEN** untargeted `update` needs bun-bin GitMv work and a full-path unit so ensure `docker build`s, and bun-bin's gate passes
- **THEN** bun-bin's gate passes before that `docker build` starts
- **AND** bun-bin’s signed overlay commit is created after that ensure attempt finishes
- **AND** withheld Bun consumers are not admitted before that commit

#### Scenario: bun-bin still commits when docker fails

- **WHEN** bun-bin rename, Manifest, egencache, and gate succeeded and ensure then fails
- **THEN** the program still creates the bun-bin signed overlay commit
- **AND** full-path units hard-fail as specified for failed ensure

#### Scenario: bun-bin gate failure prevents its commit

- **WHEN** bun-bin's gate fails before ensure starts
- **THEN** no bun-bin overlay commit is created and bun-bin is held as specified by `held-units`
- **AND** ensure proceeds with bun-bin's version at `HEAD` as specified by `ensure-materialize-image`

#### Scenario: GitMv-only bun-bin commits after egencache

- **WHEN** the only needs-work package is `dev-lang/bun-bin` and no full-path unit requires ensure
- **THEN** bun-bin’s signed overlay commit is created after egencache and its gate without waiting on docker

### Requirement: Overlay qlot GitMv file work precedes qlot-layer docker

When `update` **will ensure** a materialize image in this run and the recipe will `emerge` `dev-lisp/qlot::mndz`, and overlay qlot is selected and needs `GitMvAndManifest` work, the program SHALL complete qlot rename, `ebuild … manifest`, and package `egencache` **before** that `docker build`. The program SHALL NOT delay qlot’s signed overlay commit until ensure finishes solely because ensure ran (qlot is not an overlay wait-edge provider). Autolith and other packages SHALL NOT be withheld on qlot. Independent GitMv that the image does not emerge may overlap ensure as already specified for bun-bin.

#### Scenario: qlot Manifest before docker; commit not delayed

- **WHEN** untargeted `update` needs GitMv work on `dev-lisp/qlot` and full-path work on Autolith, and the recipe will emerge overlay qlot
- **THEN** qlot rename, Manifest, and egencache complete before that `docker build`
- **AND** qlot’s signed overlay commit is not required to wait until ensure finishes
- **AND** Autolith is not presented as waiting on `dev-lisp/qlot`

### Requirement: Overlay node-gyp file work precedes node-gyp-layer docker

When `update` **will ensure** a materialize image in this run and the recipe will `emerge` `dev-build/node-gyp::mndz`, and overlay node-gyp is selected and needs `DepsAndAssets Npm` work (or overlay rewrite that changes the emerged PV), the program SHALL complete node-gyp overlay file work (`ebuild … manifest` and package `egencache` for the PV the recipe will emerge) **before** that `docker build`. The program SHALL NOT delay node-gyp’s signed overlay commit until ensure finishes solely because ensure ran (node-gyp is not an overlay wait-edge provider). opencode, ralph-tui, and other packages SHALL NOT be withheld on node-gyp. Independent GitMv that the image does not emerge may overlap ensure as already specified for bun-bin.

#### Scenario: node-gyp Manifest before docker; commit not delayed

- **WHEN** untargeted `update` needs NpmEco work on `dev-build/node-gyp` and full-path work on opencode, and the recipe will emerge overlay node-gyp
- **THEN** node-gyp Manifest and egencache for the emerged PV complete before that `docker build`
- **AND** node-gyp’s signed overlay commit is not required to wait until ensure finishes
- **AND** opencode is not presented as waiting on `dev-build/node-gyp`

### Requirement: Overlay write waits for atom closure

Before overlay mutation of a selected package (ebuild rewrite or GitMv rename, Manifest, egencache, signed commit), `update` apply SHALL enforce overlay-internal atom closure as specified by `overlay-atom-closure`: wait for an in-selection provider whose planned remaining PVs would satisfy an unsatisfied atom, otherwise hard-fail that package without overlay mutation. Language materialize MAY overlap that provider. Assets publication SHALL follow overlay preparation and the gate order specified by `update-smoke-gate`. The wait SHALL occur before the overlay critical section and SHALL NOT be held inside it. Admission to phase-1 for ceiling wait-edges SHALL remain as specified by `overlay-apply-waves`; atom-closure wait SHALL NOT by itself withhold a package from phase-1 materialize.

#### Scenario: hk materialize overlaps usage

- **WHEN** untargeted `update` selects usage and hk, usage needs GitMv or DepsAndAssets work, and hk’s to-be-written ebuild is already satisfiable or will be after usage’s planned commit
- **THEN** hk MAY start language materialize while usage applies
- **AND** hk overlay mutation waits when current usage PVs would not satisfy the to-be-written ebuild

#### Scenario: Unsatisfied targeted consumer does not pull the provider

- **WHEN** `update dev-util/hk` would write an ebuild whose overlay-internal usage atom is unsatisfied and usage is not selected
- **THEN** hk hard-fails without overlay mutation
- **AND** usage is not added to the selection

### Requirement: Hypo-planned consumer overlay write asserts provider PV

Before overlay mutation of a `DepsAndAssets` unit whose working plan used hypothetical overlay ceiling-provider ceilings, the program SHALL apply the provider-PV assert specified by `overlay-apply-waves`. Mismatch is a unit hard-fail without overlay mutation.

#### Scenario: Ralph overlay write blocked on bun-bin PV mismatch

- **WHEN** ralph-tui would rewrite ebuilds assuming bun-bin `1.4.0` and overlay bun-bin newest non-live ebuild is not `1.4.0`
- **THEN** that unit hard-fails without rewriting ralph-tui ebuilds

### Requirement: GitMvAndManifest apply steps

For a package with technique `GitMvAndManifest` that is outdated, the apply procedure SHALL: (1) select the newest local ebuild by PV ordering; (2) verify the package’s non-live ebuilds have complete matching md5-cache as specified by the `md5-cache` capability (hard-fail with `gencache` / `gencache --force` recovery text when not); (3) verify involved paths are clean in git; (4) rename that ebuild file so its version component equals the remote PV (without inventing a revision); (5) run Portage `ebuild` on the new ebuild file with the `manifest` command from the package directory as the working directory; (6) run package-scoped Portage `egencache` for `category/package` as specified by `md5-cache`; (7) pass the unit's smoke gate as specified by `update-smoke-gate`; (8) create a signed overlay git commit for that unit’s changed paths with message `category/package: version` where `version` is the remote PV string without a leading `v`, **immediately** after the gate passes except when the overlay ceiling-provider commit-after-ensure rule above applies; (9) push the overlay as specified by `overlay-push`. Success for that package SHALL mean the commit is present in the overlay worktree HEAD and pushed, not that paths are deferred for a later package-wide commit barrier covering unrelated packages.

When the ebuild filename changes, staged paths SHALL include at least: the **old** ebuild path (so the deletion is recorded), the **new** ebuild path, the package `Manifest`, and the affected `metadata/md5-cache/` paths for that package. Staging only the new ebuild and Manifest without the old path or without cache paths after a successful egencache is insufficient. Other ebuild versions in the same directory that were not selected as newest SHALL be left in place and SHALL NOT be staged by this update except as required for shared Manifest/cache package regeneration side effects already covered by package-scoped egencache path inclusion.

A `GitMvAndManifest` package whose policy names release channels SHALL instead be applied as specified by `release-channels`: one unit per channel line, each keeping steps (2) and (5) through (9), and a prune unit for leftover versions.

#### Scenario: Rename and manifest for new PV

- **WHEN** newest local ebuild is `deno-bin-2.9.2.ebuild` and remote PV is `2.9.3`
- **THEN** the ebuild is renamed to `deno-bin-2.9.3.ebuild` and `ebuild ./deno-bin-2.9.3.ebuild manifest` runs with cwd set to the package directory

#### Scenario: Commit stages old ebuild deletion with new ebuild Manifest and cache

- **WHEN** a successful update renames `grok-build-bin-0.2.99-r1.ebuild` to `grok-build-bin-0.2.101.ebuild`, regenerates Manifest, and regenerates md5-cache
- **THEN** the signed commit for that package stages the old ebuild path (deletion), the new ebuild path, `Manifest`, and affected md5-cache paths
- **AND** after the commit the old ebuild path is not left as an unstaged deletion in the work tree solely because it was omitted from `git add`

#### Scenario: Commit message format

- **WHEN** a successful update commit is created for `dev-lang/deno-bin` at version `2.9.2`
- **THEN** the commit message is exactly `dev-lang/deno-bin: 2.9.2`

#### Scenario: Local revision does not block newer PV

- **WHEN** local newest version is `0.2.99-r1` and remote PV is `0.2.101`
- **THEN** the package is treated as outdated and the new ebuild filename uses `0.2.101` without `-r1`

#### Scenario: GitMv success is committed immediately

- **WHEN** GitMv rename, `ebuild … manifest`, package egencache, and the smoke gate succeed for a package that is not delaying commit until ensure
- **THEN** the program creates the signed overlay commit for that package before treating the package as apply success
- **AND** it does not leave those paths pending a later package-wide commit barrier

#### Scenario: GitMv gate failure is not committed

- **WHEN** GitMv rename, `ebuild … manifest`, and package egencache succeed and the smoke gate fails
- **THEN** no overlay commit is created for that unit and the unit is held as specified by `held-units`

#### Scenario: Missing cache blocks GitMv before rename

- **WHEN** the package would be updated but md5-cache is missing for a non-live ebuild
- **THEN** the unit hard-fails without renaming the ebuild

#### Scenario: Channel package is not renamed newest-only

- **WHEN** `dev-util/claude-code-bin` holds `2.1.354` and `2.1.345`, and both channels have moved
- **THEN** `update` applies one `latest` unit and one `stable` unit as specified by `release-channels`
- **AND** each unit's commit message names its own target version

### Requirement: Grok Bot GitMv rewrites the commit pin

Before `ebuild manifest` on a `dev-util/grok-bot-bin` `GitMvAndManifest` apply, the program SHALL fetch both stable download feeds again and SHALL replace the ebuild's `GROK_BOT_COMMIT` assignment with the `commitSha` of the feeds that report the planned PV. The rename to the remote PV SHALL still happen as specified for `GitMvAndManifest`. The rest of the ebuild body, including `IUSE`, `RDEPEND`, `SRC_URI` shape, and install layout, SHALL be preserved.

Apply SHALL hard-fail the package without overlay mutation when no feed reports the planned PV; the `commitSha` values of the feeds that do differ; one of their `debUrl` values is not `https://downloads.cursor.com/grokbot/stable/<commitSha>/linux/<x64|arm64>/grok-bot_<version>_<amd64|arm64>.deb` for that arch and version; or the ebuild has no such assignment.

#### Scenario: Commit moves with the version

- **WHEN** apply bumps `grok-bot-bin` from `0.61.0` to `0.62.0` and both feeds report version `0.62.0`, commit `abc123`, and `debUrl` values ending in `grok-bot_0.62.0_amd64.deb` and `grok-bot_0.62.0_arm64.deb` under that commit
- **THEN** the new ebuild is `grok-bot-bin-0.62.0.ebuild`
- **AND** its `GROK_BOT_COMMIT` assignment is `abc123`
- **AND** `IUSE` and the `/opt/grok-bot` install layout are unchanged

#### Scenario: Feed moved past the planned version

- **WHEN** the planned remote PV is `0.62.0` and both feeds fetched at apply time report `0.63.0`
- **THEN** that package hard-fails
- **AND** the overlay ebuild is not renamed

#### Scenario: One architecture is ahead

- **WHEN** the planned remote PV is `0.62.0`, the linux-x64 feed reports `0.63.0`, and the linux-arm64 feed reports `0.62.0` with commit `abc123`
- **THEN** the new ebuild is `grok-bot-bin-0.62.0.ebuild` with `GROK_BOT_COMMIT` `abc123`
- **AND** the package fails if a download for either architecture is missing under that commit

#### Scenario: Deb filename drifted

- **WHEN** a feed's `debUrl` does not end in `grok-bot_<version>_<arch>.deb` under that feed's `commitSha`
- **THEN** that package hard-fails
- **AND** `ebuild manifest` does not run for it

### Requirement: Warden GitMv preserves the ebuild body

A `GitMvAndManifest` apply for `net-analyzer/witen-warden-bin` SHALL rename the newest ebuild to the remote PV and SHALL NOT rewrite the ebuild body. Both `SRC_URI` shapes, `IUSE`, dependencies, and the install layout SHALL be unchanged aside from `${PV}` expansion at build time.

#### Scenario: Bump from 0.1.17 keeps the distfile templates

- **WHEN** apply bumps `witen-warden-bin` from `0.1.17` to `0.1.19`
- **THEN** the new ebuild is `witen-warden-bin-0.1.19.ebuild`
- **AND** its body still contains `witen-warden-${PV}-linux-amd64-glibc.tar.gz` and `witen-warden_${PV}-1_amd64.deb`
- **AND** `IUSE` and the `/usr/bin/warden` install layout are unchanged

### Requirement: Kiro CLI GitMv preserves the ebuild body

A `GitMvAndManifest` apply for `dev-util/kiro-cli-bin` SHALL rename the newest ebuild to the remote PV and SHALL NOT rewrite the ebuild body. The `SRC_URI` filename templates, libc conditionals, dependencies, and the install layout SHALL be unchanged aside from `${PV}` expansion at build time.

#### Scenario: Bump from 2.31.1 keeps the headless filenames

- **WHEN** apply bumps `kiro-cli-bin` from `2.31.1` to `2.32.0`
- **THEN** the new ebuild is `kiro-cli-bin-2.32.0.ebuild`
- **AND** its body still contains `kirocli-x86_64-linux.tar.xz`, `kirocli-aarch64-linux.tar.xz`, `kirocli-x86_64-linux-musl.tar.xz`, and `kirocli-aarch64-linux-musl.tar.xz`
- **AND** the `/usr/bin` install of `kiro-cli`, `kiro-cli-chat`, and `kiro-cli-term` is unchanged

### Requirement: Kiro IDE GitMv preserves the ebuild body

A `GitMvAndManifest` apply for `dev-util/kiro-ide-bin` SHALL rename the newest ebuild to the remote PV and SHALL NOT rewrite the ebuild body. The `SRC_URI` filename templates, `IUSE`, the policy file, and the `/opt/kiro` install layout SHALL be unchanged aside from `${PV}` expansion at build time.

#### Scenario: Bump from 1.4.5 keeps the tarball templates

- **WHEN** apply bumps `kiro-ide-bin` from `1.4.5` to `1.4.10`
- **THEN** the new ebuild is `kiro-ide-bin-1.4.10.ebuild`
- **AND** `kiro-ide-bin-1.4.5.ebuild` is not left as a second live ebuild
- **AND** the body still contains `kiro-ide-${PV}-stable-linux-x64.tar.gz` and `kiro-ide-${PV}-stable-linux-arm64.tar.gz`
- **AND** `IUSE` still enables `command-sandbox` by default and lists `microsoft-auth`
- **AND** the body still installs `/opt/kiro` and `/etc/kiro/policy.json`

### Requirement: Dirty involved paths block package update

Before mutating an apply unit, the program SHALL check that the unit’s involved paths are clean relative to git HEAD (not modified or staged with uncommitted changes). For `GitMvAndManifest`, involved paths are the newest ebuild file and the package `Manifest`, except that a channel unit's involved paths are those `release-channels` names. For each `DepsAndAssets` planned PV unit, involved paths are the template or target ebuild path for that PV and the package `Manifest`. If any involved path is dirty, the unit SHALL hard-fail without mutating. Dirtiness of unrelated paths SHALL NOT fail the unit. After a prior unit in the same package has successfully committed, dirt from that unit SHALL NOT remain uncommitted and therefore SHALL NOT cause the next unit’s dirty check to fail solely due to that prior unit’s work.

#### Scenario: Dirty Manifest fails package

- **WHEN** the package `Manifest` has uncommitted modifications before a unit starts
- **THEN** the update unit hard-fails and the ebuild is not renamed or rewritten

#### Scenario: Unrelated dirty file does not fail package

- **WHEN** only a different package’s files are dirty
- **THEN** dirty checks for the current unit still pass

#### Scenario: Prior committed PV does not dirty-fail next PV

- **WHEN** a DepsAndAssets package materializes planned PV `0.82.0` successfully (including its signed overlay commit) and then materializes planned PV `0.84.0` on a tree with no foreign dirt
- **THEN** the dirty check for `0.84.0` passes even though `0.82.0` updated the shared `Manifest` earlier in the same `update` run

#### Scenario: Prior channel unit does not dirty-fail the next

- **WHEN** the `latest` unit of `dev-util/claude-code-bin` commits and the `stable` unit starts on a tree with no foreign dirt
- **THEN** the `stable` unit's dirty check passes

### Requirement: Parallel work then serial signed commits

Package check, md5-cache consistency gate, dirty verification, vendor construction, and `ebuild … manifest` work SHALL be allowed to run concurrently across **admitted** packages, except that assets-repository git commit, push, and GitHub release publish for a shared assets worktree SHALL be mutually excluded, and package-scoped `egencache` together with overlay git index mutations (`git add` and `git commit`) and the overlay push SHALL be mutually excluded via an overlay critical section. Smoke gates SHALL use package execution slots as specified by `update-smoke-gate` and SHALL NOT hold the overlay critical section. Ebuild rename, ebuild content write, and ebuild deletion MAY overlap manifest, vendor construction, and language materialize of other admitted packages. An observation of overlay ebuild names and bodies for atom closure, reverse-dep keep, or an ensure floor, together with the ebuild rename, content write, or deletion that publishes the decision from that observation, SHALL be mutually excluded across packages. That ebuild exclusion SHALL NOT include `ebuild … manifest`, package `egencache`, overlay git index mutations, the atom-closure wait, language materialize, assets publish, or image ensure's `docker build`. `outdated`, package check, and the plan phase SHALL NOT take the ebuild exclusion. Admission of selected packages to that concurrent phase-1 work SHALL honor overlay wait-edges as specified by `overlay-apply-waves`: a consumer withheld on an overlay ceiling provider SHALL NOT start phase-1 while that provider still needs work in this run. Atom-closure wait specified by `overlay-atom-closure` SHALL NOT by itself withhold phase-1 materialize; it SHALL block overlay mutation only, and SHALL wait outside the overlay critical section and outside the ebuild exclusion. The program SHALL create each unit’s signed overlay commit immediately after that unit’s successful overlay mutation, manifest, egencache, smoke gate, assets publish when applicable, and published-asset verification (commit-on-unit-success), except the overlay ceiling-provider GitMv commit-after-ensure rule. The program SHALL NOT defer all overlay commits until after every selected package has finished apply work. Global ordering of overlay commits by `category/package` is NOT required under concurrent apply; each commit SHALL include only paths belonging to that unit (including that unit’s md5-cache paths). Each overlay and assets commit SHALL sign with GPG (`git commit` with signing enabled); the program SHALL NOT create unsigned commits as a fallback. The program SHALL NOT read or store the GPG passphrase. Immediately before each signed overlay or assets commit, the program SHALL apply GPG sign readiness for that commit’s worktree (agent cache check; unlock when cold; terminal pinentry environment) as specified by the gpg-sign-readiness capability. Signing failure, including readiness or unlock failure, SHALL be a hard failure for that unit and SHALL NOT leave an unsigned commit recorded as success.

#### Scenario: No successful units create no overlay commits

- **WHEN** every package is soft-skipped or hard-fails before a successful apply unit commit
- **THEN** the program creates no overlay git commits for those packages and does not need to prompt for GPG solely for deferred overlay commits

#### Scenario: Isolated paths per overlay commit

- **WHEN** two packages A and B both apply successfully
- **THEN** each resulting overlay commit includes only paths belonging to that package’s unit

#### Scenario: Signing failure is hard failure

- **WHEN** git commit signing fails for a unit after overlay mutation
- **THEN** that unit is recorded as a hard failure and the program does not leave an unsigned commit for it as success

#### Scenario: Assets publish serialized

- **WHEN** two packages need assets publish concurrently
- **THEN** only one package at a time performs assets commit, push, and release on the shared assets worktree

#### Scenario: Overlay commits serialized under lock

- **WHEN** two packages finish overlay mutation concurrently and both need overlay commits
- **THEN** only one overlay `egencache`/`git add`/`git commit`/`git push` critical section runs at a time

#### Scenario: Gate does not hold the overlay lock

- **WHEN** unit A is in its smoke gate and unit B is ready to commit
- **THEN** B may commit and push while A's gated run is active

#### Scenario: Readiness runs before assets signed commit

- **WHEN** a package publishes assets with a signed git commit and the signing keygrip cache is cold
- **THEN** the program performs GPG readiness for the assets worktree before that commit

#### Scenario: Readiness runs before overlay signed commit

- **WHEN** a unit creates a signed overlay commit and the signing keygrip cache is cold
- **THEN** the program performs GPG readiness for the overlay worktree before that commit

#### Scenario: Overlay commit not deferred to end barrier

- **WHEN** package A completes a successful GitMv unit while package B is still vendoring
- **THEN** package A’s overlay commit may already exist in HEAD before package B finishes apply work

#### Scenario: Withheld consumer does not share phase-1 with its provider

- **WHEN** bun-bin needs work and ralph-tui is withheld on bun-bin
- **THEN** ralph-tui phase-1 (vendor construction, ebuild rewrite, manifest) does not run concurrently with bun-bin phase-1

#### Scenario: Atom-closure wait does not hold the overlay lock

- **WHEN** a consumer is waiting for a provider signed commit so its to-be-written ebuild will be atom-closed
- **THEN** the consumer is not inside the overlay critical section while waiting
- **AND** the consumer is not inside the ebuild exclusion while waiting
- **AND** the provider can still obtain that critical section and can still publish its ebuild

#### Scenario: Manifest overlaps another package's ebuild publish

- **WHEN** admitted package A is running `ebuild … manifest` and admitted package B renames or rewrites its own ebuild
- **THEN** those two steps may overlap
- **AND** the process does not abort with an uncaught missing-file exception from B's ebuild

#### Scenario: Independent GitMv packages both commit

- **WHEN** untargeted `update` admits two independent `GitMvAndManifest` packages that both need work and `--jobs` is greater than 1
- **THEN** each package that succeeds has its own signed overlay commit
- **AND** the process does not abort because one package listed the other's ebuild and then found that path gone

#### Scenario: Check and plan stay outside the ebuild exclusion

- **WHEN** the operator runs `outdated` or the plan phase of `update` with `--net-jobs` greater than 1
- **THEN** per-package check and plan work still runs concurrently up to that net jobs limit
- **AND** that work does not take the apply ebuild exclusion

### Requirement: Half-applied package warning

When a unit hard-fails after the ebuild was renamed or rewritten but before a successful signed overlay commit (for example `ebuild manifest` failure, `egencache` failure, or signing failure after mutation), and the unit is not held as specified by `held-units`, the program SHALL log an error and a warning that the package directory may be left dirty or half-applied so a later dirty check or md5-cache consistency gate can explain retry failures, and SHALL mention that cache reconciliation may require `gencache` or `gencache --force` when ebuild and cache disagree. A held unit SHALL NOT produce this warning.

#### Scenario: Manifest failure after rename warns dirty

- **WHEN** rename succeeds and `ebuild … manifest` fails
- **THEN** the program logs an error for the failure and a warning that the package tree may be dirty

#### Scenario: egencache failure after manifest warns cache repair

- **WHEN** rename and manifest succeed and package egencache fails
- **THEN** the program logs an error and a warning that mentions possible need for `gencache` / `gencache --force` before retry

#### Scenario: Held unit does not warn dirty

- **WHEN** a unit fails its gate and is held and rolled back
- **THEN** the program does not log the half-applied warning for that unit

### Requirement: Overlay is a git worktree for update

The `update` apply path SHALL require the overlay path to be inside a git work tree. If it is not, the program SHALL hard-fail on the spine or at the start of apply with an error (no partial updates).

#### Scenario: Non-git overlay fails

- **WHEN** the configured overlay path is not a git work tree
- **THEN** the program logs an error and does not apply package updates

### Requirement: DepsAndAssets is a first-class apply technique

`DepsAndAssets` SHALL be a first-class apply technique for Go, Npm, Bun, Cargo, Sbcl, Uv, and Pdm ecosystems. Apply SHALL plan via runtime lanes, materialize or reuse distfiles, publish assets on the full path, rewrite overlay ebuilds, verify Manifest digests, and commit per successful PV unit as specified by `deps-assets`, `runtime-lanes`, `go-vendor-assets`, `npm-deps-assets`, `bun-deps-assets`, `cargo-crates-assets`, `sbcl-deps-assets`, `uv-deps-assets`, and `pdm-deps-assets`. Soft-skip solely for “unsupported vendor/deps/crates assets” SHALL NOT apply to packages configured with `DepsAndAssets`.

#### Scenario: DepsAndAssets package is not soft-skipped as unsupported

- **WHEN** apply runs for a package with technique `DepsAndAssets` that needs work
- **THEN** the program does not soft-skip solely because vendor, deps, or crates assets are required

#### Scenario: Uv package is not soft-skipped as unsupported

- **WHEN** apply runs for a `DepsAndAssets Uv` package that needs work
- **THEN** the program does not soft-skip solely because a deps tarball is required

#### Scenario: Pdm package is not soft-skipped as unsupported

- **WHEN** apply runs for a `DepsAndAssets Pdm` package that needs work
- **THEN** the program does not soft-skip solely because a deps tarball is required

### Requirement: codex-as-mcp policy entry

The canonical hardcoded policy map SHALL include `dev-util/codex-as-mcp` with GitHub source `kky42/codex-as-mcp`, tag prefix `v`, technique `DepsAndAssets` ecosystem `Uv`, lock at the repository root, and an empty runtime-lane arch allowlist. The package SHALL NOT be an overlay wait-edge provider and SHALL NOT be emerged by the materialize image.

#### Scenario: Policy resolution

- **WHEN** policy is resolved for `dev-util/codex-as-mcp`
- **THEN** the technique is `DepsAndAssets Uv` with no lock subdirectory
- **AND** the source is GitHub `kky42/codex-as-mcp` with tag prefix `v`
- **AND** the arch allowlist is empty

#### Scenario: Target does not select a version

- **WHEN** `outdated` or `update` selects `dev-util/codex-as-mcp`, or the unambiguous bare name `codex-as-mcp`
- **THEN** both tokens resolve to the same inventory key
- **AND** target PVs come from comparable tags and the Python runtime lanes
- **AND** the commands do not interpret a supplied version as a CLI version pin

#### Scenario: Not an image or wait-edge provider

- **WHEN** policy is resolved for `dev-util/codex-as-mcp`
- **THEN** the package is not an overlay wait-edge provider and is not emerged by the materialize image

### Requirement: cmake-language-server policy entry

The canonical hardcoded policy map SHALL include `dev-util/cmake-language-server` with GitHub source `regen100/cmake-language-server`, tag prefix `v`, technique `DepsAndAssets` ecosystem `Pdm`, lock at the repository root, and an empty runtime-lane arch allowlist. The package SHALL NOT be an overlay wait-edge provider and SHALL NOT be emerged by the materialize image.

#### Scenario: Policy resolution

- **WHEN** policy is resolved for `dev-util/cmake-language-server`
- **THEN** the technique is `DepsAndAssets Pdm` with no lock subdirectory
- **AND** the source is GitHub `regen100/cmake-language-server` with tag prefix `v`
- **AND** the arch allowlist is empty

#### Scenario: Target does not select a version

- **WHEN** `outdated` or `update` selects `dev-util/cmake-language-server`, or the unambiguous bare name `cmake-language-server`
- **THEN** both tokens resolve to the same inventory key
- **AND** target PVs come from comparable tags and the Python runtime lanes
- **AND** the commands do not interpret a supplied version as a CLI version pin

#### Scenario: Not an image or wait-edge provider

- **WHEN** policy is resolved for `dev-util/cmake-language-server`
- **THEN** the package is not an overlay wait-edge provider and is not emerged by the materialize image

### Requirement: kiro-cli-bin policy entry

The canonical hardcoded policy map SHALL include `dev-util/kiro-cli-bin` with HttpJson URL `https://desktop-release.q.us-east-1.amazonaws.com/latest/manifest.json`, version field `version`, technique `GitMvAndManifest`, and the architectures `amd64` and `arm64`. The package SHALL NOT be an overlay wait-edge provider and SHALL NOT be emerged by the materialize image.

#### Scenario: Policy resolution

- **WHEN** policy is resolved for `dev-util/kiro-cli-bin`
- **THEN** the technique is `GitMvAndManifest`
- **AND** the source is that HttpJson manifest URL with field `version`
- **AND** the architectures are `amd64` and `arm64`

#### Scenario: Target does not select a version

- **WHEN** `outdated` or `update` selects `dev-util/kiro-cli-bin`, or the unambiguous bare name `kiro-cli-bin`
- **THEN** both tokens resolve to the same inventory key
- **AND** the remote PV comes from the manifest `version` field
- **AND** the commands do not interpret a supplied version as a CLI version pin

#### Scenario: Not an image or wait-edge provider

- **WHEN** policy is resolved for `dev-util/kiro-cli-bin`
- **THEN** the package is not an overlay wait-edge provider and is not emerged by the materialize image

### Requirement: kiro-ide-bin policy entry

The canonical hardcoded policy map SHALL include `dev-util/kiro-ide-bin` with HttpJson URLs `https://prod.download.desktop.kiro.dev/stable/metadata-linux-x64-stable.json` and `https://prod.download.desktop.kiro.dev/stable/metadata-linux-arm64-stable.json`, version field `currentRelease`, technique `GitMvAndManifest`, and the architectures `amd64` and `arm64`. The package SHALL NOT be an overlay wait-edge provider and SHALL NOT be emerged by the materialize image.

#### Scenario: Policy resolution

- **WHEN** policy is resolved for `dev-util/kiro-ide-bin`
- **THEN** the technique is `GitMvAndManifest`
- **AND** the source is HttpJson on those two stable metadata URLs with field `currentRelease`
- **AND** the architectures are `amd64` and `arm64`

#### Scenario: Target does not select a version

- **WHEN** `outdated` or `update` selects `dev-util/kiro-ide-bin`, or the unambiguous bare name `kiro-ide-bin`
- **THEN** both tokens resolve to the same inventory key
- **AND** the remote PV is the lower `currentRelease` of the two documents
- **AND** the commands do not interpret a supplied version as a CLI version pin

#### Scenario: Not an image or wait-edge provider

- **WHEN** policy is resolved for `dev-util/kiro-ide-bin`
- **THEN** the package is not an overlay wait-edge provider and is not emerged by the materialize image

### Requirement: DepsAndAssets multi-lane apply

For packages with technique `DepsAndAssets`, apply SHALL use the runtime-lane planner for the package’s ecosystem to obtain the planned set of PVs and KEYWORDS, materialize each PV that needs work (full or reuse path), commit each successful unit before the next, and perform prune of non-live ebuilds after all planned PVs succeed as specified by `runtime-lanes` and `overlay-atom-closure` (planned unique PVs union reverse-dep keep). Multi-PV ordering and failure isolation SHALL match multi-unit behavior (later unit failure does not roll back earlier committed units).

When more than one planned PV needs work in the same package apply, the program SHALL order those units so that **missing** planned PVs (no local non-live ebuild at that PV) are materialized **before** pure **content-fix** units (a local non-live ebuild at that PV exists but ebuild content, KEYWORDS, runtime field, and/or Manifest dist entry is inadequate). Within each of those two groups, ordering SHALL be stable by PV comparison (numeric components ascending). A PV that is missing SHALL be classified as missing for this order even if content-fix checks would also apply. This order SHALL keep discovery-time donor ebuild paths usable for new-PV template reads that fall back to an existing local ebuild, so a content-fix revision bump does not delete that donor path before missing PVs run.

#### Scenario: Multiple planned PVs

- **WHEN** the plan contains two distinct PVs that both need materialization and both succeed
- **THEN** the first PV’s overlay commit exists in HEAD before the second PV’s mutation begins

#### Scenario: Missing PV before content-fix revision bump

- **WHEN** a package has a local ebuild at PV `0.82.0` that needs a content-fix revision bump and the plan also requires a missing newer PV `0.88.0`
- **THEN** apply materializes `0.88.0` (including its overlay mutation using an existing local ebuild as template when needed) before the content-fix unit rewrites and replaces the `0.82.0` revision path
- **AND** the content-fix unit’s signed overlay commit does not run before the missing PV unit has completed its template read for overlay rewrite

#### Scenario: Only content-fix units keep PV order

- **WHEN** every planned PV that needs work already has a local non-live ebuild (content-fix only; no missing PVs)
- **THEN** units run in stable ascending PV order among those content-fix units

#### Scenario: Prune keeps a reverse-dep PV

- **WHEN** a DepsAndAssets provider’s unique planned set is one PV and a remaining consumer ebuild requires another on-disk provider PV by exact pin
- **THEN** after successful apply that extra PV remains

### Requirement: Reuse path does not take assets publish critical section

When a planned PV is materialized via the reuse path (existing release asset), the program SHALL NOT hold the assets-repo git critical section solely for that PV’s materialization. Full-path publish for other packages or other PVs SHALL continue to serialize assets git/push/release as specified by `assets-publish`.

#### Scenario: Reuse while another package publishes

- **WHEN** package A reuses an existing release asset and package B needs a full assets publish
- **THEN** package A’s reuse work does not block on the assets git lock for commit/push/release of A’s PV

### Requirement: A GitMvAndManifest version unit leaves other versions

The unit that moves a `GitMvAndManifest` package to a new version SHALL leave the package's other versions in place. `leftover-versions` specifies when `update` removes them, and `release-channels` does so for a package with release channels. The rename of the newest ebuild SHALL honor the rename-away guard of `overlay-atom-closure`, except that a `dev-lang/bun-bin` compile pin SHALL be kept by adding the latest version and rewriting the pin's SLOT as specified for bun-bin.

#### Scenario: Binary update does not delete siblings

- **WHEN** a `GitMvAndManifest` package directory has two ebuild versions and newest is renamed to a new remote PV
- **THEN** the non-selected older ebuild is left in place by that unit

#### Scenario: Rename-away of a required exact pin fails

- **WHEN** GitMv would rename the only matching provider PV away from an exact pin still required by a remaining consumer ebuild, and the provider is not bun-bin compile-pin keep
- **THEN** the GitMv unit hard-fails without renaming

#### Scenario: bun-bin compile pin does not hard-fail rename-away

- **WHEN** bun-bin GitMv would move newest `1.3.14` to `1.4.2` and a remaining opencode ebuild contains `=dev-lang/bun-bin-1.3.14` or `~dev-lang/bun-bin-1.3.14`
- **THEN** the unit does not hard-fail solely for that pin
- **AND** apply adds latest and keeps `1.3.14` as specified for bun-bin GitMv add-latest

### Requirement: bun-bin GitMv adds latest when a compile pin must stay

When `GitMvAndManifest` for `dev-lang/bun-bin` would otherwise rename the newest non-live ebuild from PV Old to remote PV New, and dropping Old would leave a retained consumer’s compile-pin overlay atom in the prospective commit (`=dev-lang/bun-bin-Old` or `~dev-lang/bun-bin-Old`) unsatisfied, the program SHALL **not** rename Old away. It SHALL instead: (1) add `bun-bin-New.ebuild` with `SLOT="0"` (copying the template body from Old, then setting SLOT and install-layout conditionals for newest); (2) rewrite Old’s ebuild to `SLOT="${Old PV}"` so it remains the versioned-only pin; (3) run `ebuild … manifest` and package `egencache` covering both ebuilds; (4) create the signed overlay commit staging the new ebuild, the rewritten Old ebuild, `Manifest`, and md5-cache paths. When Old is not required as an exact pin, bun-bin GitMv SHALL keep renaming the newest ebuild to New as specified for other `GitMvAndManifest` packages.

#### Scenario: Pin kept while latest is added

- **WHEN** bun-bin newest is `1.3.14` with `SLOT="0"`, remote latest is `1.4.2`, and a remaining opencode ebuild contains `=dev-lang/bun-bin-1.3.14` or `~dev-lang/bun-bin-1.3.14`
- **THEN** apply adds `bun-bin-1.4.2.ebuild` with `SLOT="0"`
- **AND** `bun-bin-1.3.14.ebuild` remains with `SLOT="1.3.14"`
- **AND** `1.3.14` is not renamed away

#### Scenario: Unpinned bun-bin still renames

- **WHEN** bun-bin newest is `1.4.2` and no remaining overlay ebuild contains `=dev-lang/bun-bin-1.4.2` or `~dev-lang/bun-bin-1.4.2`
- **THEN** GitMv may rename `bun-bin-1.4.2.ebuild` to the remote newer PV as for other GitMv packages

### Requirement: Assets publish failure does not cancel sibling packages

A hard failure during assets commit, push, or release for one package SHALL NOT abort in-progress or pending apply attempts for other packages. Only that package’s overlay mutation SHALL be skipped.

#### Scenario: One assets failure others continue

- **WHEN** package A fails assets push and package B is still applying
- **THEN** package B may still complete successfully and the program continues until all selected packages are processed

### Requirement: Apply outcomes independent of internal module layout

Apply behavior specified for `GitMvAndManifest` and `DepsAndAssets` (including hard-fail vs soft-skip classification, dirty-path checks, md5-cache gate before mutation, commit-on-unit-success, and assets publish coordination) SHALL hold regardless of how apply code is partitioned across library modules. Reorganizing apply source files SHALL NOT by itself change operator-visible update outcomes or exit-code policy.

#### Scenario: Module split does not change hard-fail folding

- **WHEN** update produces the same set of per-unit hard-fail and soft-skip outcomes before and after an internal apply module split
- **THEN** process hard-fail folding (exit failure only when any hard-fail occurred) remains the same

#### Scenario: Md5 gate still blocks before mutation

- **WHEN** a package would be updated but md5-cache is missing or mismatched for a non-live ebuild
- **THEN** the unit hard-fails without renaming or rewriting the ebuild, independent of which apply module implements the gate

### Requirement: Known apply hard-fail classes are identifiable

When an apply unit hard-fails for one of the following known classes, the operator-facing message SHALL identify the class of problem and remain actionable (recovery or next step when applicable):

1. Involved paths dirty in git  
2. Package md5-cache incomplete or mismatched (with gencache / gencache --force guidance as already required by md5-cache capability)  
3. Missing `assets-path` when DepsAndAssets requires assets publish  
4. Missing GitHub token when DepsAndAssets requires release publish  
5. Invalid package key  
6. Runtime-lane planning produced zero planned package PVs  
7. Missing donor or template ebuild path when a DepsAndAssets unit must read an existing ebuild to rewrite or create a planned PV  
8. `ebuild … manifest` failure attributable to sticky DISTDIR or distfiles ownership (operation not permitted on rename under distfiles), with guidance toward a user-owned manager distfiles path as specified by `manager-distfiles`
9. Overlay wait-edge refuse (unselected provider, plan-delta) or fail-closed provider latest-fetch, naming the provider, as specified by `overlay-apply-waves`
10. Overlay wait-edge provider hard-fail causing a withheld consumer to fail, naming the provider, as specified by `overlay-apply-waves`
11. Smoke gate failure, naming the failed run, its stage or skip reason, and its log, as specified by `update-smoke-gate`
12. Gate dependency cycle, naming every package in the cycle
13. Published-asset verification failure, naming the URL and the mismatch, as specified by `assets-publish`
14. Overlay push failure, naming the `git push` the operator can run, as specified by `overlay-push`
15. Unit stopped because publishing halted, naming the push failure that halted it
16. Unit not started because a failed image provider left changes in the overlay, naming the provider and its changed paths, as specified by "Units blocked by a dirty image provider report their own failure"

When the selected template or donor ebuild path does not exist on disk at read time, the unit SHALL hard-fail with a message that identifies the missing template/donor (including package and path or planned PV when known) and SHALL NOT abort the process with an uncaught filesystem exception. Internal representation of these failures MAY be structured types, but the operator message SHALL NOT be an opaque empty string.

#### Scenario: Dirty paths message is identifiable

- **WHEN** a unit hard-fails because involved ebuild and/or Manifest paths are dirty
- **THEN** the hard-fail message indicates dirty involved paths (or equivalent clear wording)

#### Scenario: Missing assets-path message is identifiable

- **WHEN** a DepsAndAssets unit hard-fails because assets-path is not configured
- **THEN** the hard-fail message indicates that assets-path is required

#### Scenario: Missing donor template is hard-fail not crash

- **WHEN** a DepsAndAssets unit would read a template or donor ebuild path that does not exist
- **THEN** that unit hard-fails with a message identifying missing donor or template
- **AND** the process does not terminate solely via an uncaught openFile / does-not-exist IOException for that path

#### Scenario: Sticky distfiles manifest failure is identifiable

- **WHEN** a unit hard-fails because `ebuild … manifest` failed with an operation-not-permitted rename under distfiles
- **THEN** the hard-fail message indicates a sticky or ownership distfiles problem and points at configuring a private manager distfiles path

#### Scenario: Overlay refuse names the provider

- **WHEN** ralph-tui hard-fails because bun-bin is unselected and plan-delta holds
- **THEN** the hard-fail message names `dev-lang/bun-bin` and is not an opaque empty string

#### Scenario: Gate failure is identifiable

- **WHEN** a unit hard-fails because its gated run failed in its build stage
- **THEN** the hard-fail message says the smoke gate failed, names `fail: build`, and names the run's log path

#### Scenario: Halted unit is identifiable

- **WHEN** a unit is stopped because an earlier overlay push failed
- **THEN** the hard-fail message says publishing halted and names the unit whose push failed

#### Scenario: Unit blocked by a dirty image provider is identifiable

- **WHEN** a unit waiting for the final image hard-fails because node-gyp failed and left `dev-build/node-gyp` changed
- **THEN** the hard-fail message says the unit did not start and names `dev-build/node-gyp` and the changed paths

### Requirement: Ebuild manifest runs under manager distfiles environment

When apply runs Portage `ebuild` with the `manifest` command, that invocation SHALL use the effective manager distfiles environment required by `manager-distfiles` (`DISTDIR` set to the effective path; `GENTOO_MIRRORS` empty), not an unset environment that silently inherits a host sticky system DISTDIR by default.

#### Scenario: GitMv manifest uses manager DISTDIR

- **WHEN** a `GitMvAndManifest` unit runs `ebuild … manifest`
- **THEN** the ebuild process receives `DISTDIR` set to the effective manager distfiles path

#### Scenario: DepsAndAssets manifest uses manager DISTDIR

- **WHEN** a `DepsAndAssets` unit runs `ebuild … manifest`
- **THEN** the ebuild process receives `DISTDIR` set to the effective manager distfiles path

### Requirement: Overlay ebuild observation is coherent and fails closed

When apply observes overlay ebuild names and bodies for atom closure, reverse-dep keep, or an ensure floor, that observation SHALL be a single set: every included ebuild is the complete body under the name in that set. The program SHALL NOT treat an ebuild as absent because a read failed after the name was listed, and then continue the decision. If a listed overlay ebuild cannot be read, the unit performing the observation SHALL hard-fail without overlay mutation. The operator message SHALL name the missing or unreadable path and SHALL NOT be an uncaught filesystem exception. Other selected packages SHALL continue. Image ensure SHALL fail before `docker build` when its own overlay floor observation cannot be read, and that failure SHALL name the path.

The ebuild rename, content write, or deletion that publishes the decision SHALL be part of the same exclusion hold as the observation that justified it. A later observation SHALL be taken after an atom-closure wait, and the publish SHALL happen only when that later observation shows the package's overlay-internal atoms satisfied.

#### Scenario: Reader sees a complete ebuild on either side of a rename

- **WHEN** package A reads package B's ebuild for atom closure or reverse-dep keep while package B renames that ebuild
- **THEN** A observes either B's complete pre-rename body or B's complete post-rename body
- **AND** A does not treat B's ebuild as absent solely because the path disappeared between listing and reading
- **AND** the process does not abort with an uncaught missing-file exception

#### Scenario: Unreadable ebuild hard-fails the observer

- **WHEN** an atom-closure, reverse-dep keep, or ensure-floor observation cannot read an overlay ebuild path it listed
- **THEN** the observing unit or image ensure hard-fails
- **AND** the message names that path
- **AND** the observing package does not rename, rewrite, or delete an ebuild from that failed observation
- **AND** other selected packages may still succeed

#### Scenario: Publish uses the observation that found the atoms satisfied

- **WHEN** a package's overlay-internal atoms are unsatisfied until a selected provider finishes, and a later observation shows those atoms satisfied
- **THEN** the package publishes its ebuild only in the same exclusion hold as that satisfied observation
- **AND** another package's ebuild rename, content write, or deletion does not land between that observation and this publish

### Requirement: An unexpected failure during apply ends the update

When an unexpected error is raised during apply and the program does not report it as a unit hard-fail or a failed ensure, the program SHALL end the update with that error. It SHALL NOT keep waiting for packages that can no longer be admitted, and it SHALL NOT report success.

#### Scenario: Delayed bun-bin commit raises while consumers wait

- **WHEN** the delayed bun-bin signed commit raises an unexpected error while a Bun consumer is withheld and an independent package is still running
- **THEN** the update ends promptly with that error
- **AND** the program does not wait for the withheld consumer or the independent package to finish

#### Scenario: Unexpected error in one package's apply

- **WHEN** an unexpected error is raised during one package's apply and other packages are waiting for work
- **THEN** the update ends promptly with that error
- **AND** the program does not report the run as successful

#### Scenario: Reported failures are not affected

- **WHEN** a unit hard-fails with a message, or ensure fails with a message
- **THEN** the update continues for independent packages as already specified
- **AND** this requirement does not end the update

### Requirement: Signed overlay commits contain only the validated unit changes

Each signed overlay commit SHALL use the validated candidate tree formed by applying only the unit's exact path changes to its committed parent. The program SHALL verify that the parent is current when advancing the branch. Unrelated staged and unstaged changes SHALL remain intact.

#### Scenario: Unrelated staged work stays out of the signed commit

- **WHEN** usage has a ready update candidate and a user already staged an unrelated ebuild edit
- **THEN** the usage commit contains only the validated usage unit changes
- **AND** the unrelated edit remains staged

### Requirement: Candidate rejection preserves unrelated overlay work

If closure validation rejects a prepared unit, the program SHALL restore only that unit's uncommitted changes when safe. If safe restoration cannot be established, it SHALL preserve the prepared changes and identify the affected paths. The outcome SHALL name the reason and report any assets already published by the unit. A stale smoke gate does not reject the unit: it follows the re-gate and `stale-gate` hold rules of `update-smoke-gate` and `held-units`.

#### Scenario: A rejected prune leaves earlier commits and unrelated edits intact

- **WHEN** a prepared prune is rejected because a newly committed consumer requires a version the prune would remove
- **THEN** the program restores the prune's ebuild, Manifest, and cache changes when safe
- **AND** the consumer commit, earlier provider commits, and unrelated staged and unstaged edits remain intact

#### Scenario: A concurrent edit prevents safe restoration

- **WHEN** a rejected unit's prepared paths can no longer be safely restored without overwriting other work
- **THEN** the program leaves the affected changes in place and reports the paths

#### Scenario: A stale gate is discovered after asset publication

- **WHEN** assets were published for a gated unit whose gate then goes stale before signing
- **THEN** the program gates the unit again against its published release
- **AND** if that re-gate also goes stale, the unit is held with reason `stale-gate` and the report names the already-published assets

#### Scenario: A stale gate is not a candidate rejection

- **WHEN** a unit's passed gate is stale and its latest candidate passes closure validation
- **THEN** the unit is re-gated or held, and the overlay paths are restored only by the hold's rollback

### Requirement: Prune is a separately gated apply unit

When pruning removes ebuilds, `update` SHALL prepare Manifest and package cache, gate the prune candidate, then create and push a separate signed commit. The gate SHALL NOT hold the overlay critical section. Earlier successful PV commits SHALL remain intact if prune fails, is held, or is deferred. Prune SHALL NOT publish assets.

#### Scenario: Prune-only success

- **WHEN** prune is the only work and its gate passes
- **THEN** one signed prune commit containing the verified deletions and metadata is created and pushed

#### Scenario: Prune failure follows a PV commit

- **WHEN** a PV unit commits and the subsequent prune gate fails
- **THEN** the prune is held without creating its commit and the earlier PV commit remains intact

### Requirement: Prune preparation interruption is recoverable

The prune unit SHALL register recovery before deletion. Interruptions and publishing halts after mutation SHALL follow `held-units`; ordinary Manifest or cache preparation failures SHALL follow the existing half-applied failure policy. Candidate rejection SHALL follow the existing safe-restoration policy.

#### Scenario: Publishing halts during prune

- **WHEN** publishing halts after prune has changed paths but before its commit
- **THEN** prune is held and safely restored after capture, leaving earlier commits intact

### Requirement: Units blocked by a dirty image provider report their own failure

When the final image cannot be built because a failed image provider left changes in the overlay, each unit waiting for that image SHALL hard-fail with its own message. The message SHALL name the provider and its changed paths and say the unit did not start. It SHALL NOT repeat the provider's diagnostic or held path. The waiting unit SHALL NOT get a held entry.

#### Scenario: Cargo unit blocked by node-gyp's leftover changes

- **WHEN** node-gyp's gate fails, its held entry cannot be saved, and hk waits for the final image
- **THEN** hk hard-fails with a message naming `dev-build/node-gyp` and its changed paths and saying hk did not start
- **AND** hk's message does not contain node-gyp's smoke diagnostic or a held-entry path
- **AND** no held entry is written for hk
- **AND** `update` exits with status `1`

#### Scenario: Clean provider failure does not block

- **WHEN** node-gyp's gate fails and its hold rolls it back to `HEAD`
- **THEN** units waiting for the final image are not failed because of node-gyp

### Requirement: claude-code-bin policy entry

The canonical hardcoded policy map SHALL include `dev-util/claude-code-bin` with technique `GitMvAndManifest`, the `latest` and `stable` release channels specified by `update-source`, and the architectures `amd64` and `arm64`. The package SHALL NOT be an overlay wait-edge provider and SHALL NOT be emerged by the materialize image.

#### Scenario: Policy resolution

- **WHEN** policy is resolved for `dev-util/claude-code-bin`
- **THEN** the technique is `GitMvAndManifest` with channels `latest` then `stable`
- **AND** the architectures are `amd64` and `arm64`

#### Scenario: Target does not select a version

- **WHEN** `outdated` or `update` selects `dev-util/claude-code-bin`, or the unambiguous bare name `claude-code-bin`
- **THEN** both tokens resolve to the same inventory key
- **AND** the target versions come from the channel feeds, not from a supplied version

### Requirement: Claude Code channel units copy the ebuild body

A channel unit for `dev-util/claude-code-bin` SHALL write the new ebuild with the newest local ebuild's body unchanged. `SRC_URI` templates, `IUSE`, `REQUIRED_USE`, dependencies, the drop-in and the prefix wrapper SHALL be unchanged aside from `${PV}` expansion at build time.

#### Scenario: Bump keeps the CDN templates

- **WHEN** apply writes `claude-code-bin-2.1.355.ebuild` from `claude-code-bin-2.1.354.ebuild`
- **THEN** the two files have identical bodies

### Requirement: Anthropic key package policy entry

The canonical hardcoded policy map SHALL include `sec-keys/openpgp-keys-anthropic-claude-code` with technique `Unsupported` and a reason saying that Anthropic publishes the key at an unversioned URL and that a key change is a manual bump. `update` SHALL soft-skip the package with that reason and leave its ebuild in place.

#### Scenario: update soft-skips

- **WHEN** `update` selects `sec-keys/openpgp-keys-anthropic-claude-code`
- **THEN** the package is soft-skipped with the unsupported reason
- **AND** the ebuild filename stays `openpgp-keys-anthropic-claude-code-20260401.ebuild`

### Requirement: claude-desktop-bin policy entry

The canonical hardcoded policy map SHALL include `dev-util/claude-desktop-bin` with technique `GitMvAndManifest`, the apt package index source specified by `update-source`, no release channels, and the architectures `amd64` and `arm64`. The package SHALL NOT be an overlay wait-edge provider and SHALL NOT be emerged by the materialize image.

#### Scenario: Policy resolution

- **WHEN** policy is resolved for `dev-util/claude-desktop-bin`
- **THEN** the technique is `GitMvAndManifest` with an apt package index source
- **AND** the policy names no release channel and the architectures `amd64` and `arm64`

#### Scenario: Target does not select a version

- **WHEN** `outdated` or `update` selects `dev-util/claude-desktop-bin`, or the unambiguous bare name `claude-desktop-bin`
- **THEN** both tokens resolve to the same inventory key
- **AND** the remote PV comes from the package indexes, not from a supplied version

#### Scenario: Not an image or wait-edge provider

- **WHEN** policy is resolved for `dev-util/claude-desktop-bin`
- **THEN** the package is not an overlay wait-edge provider and is not emerged by the materialize image

### Requirement: Claude Desktop GitMv preserves the ebuild body

A `GitMvAndManifest` apply for `dev-util/claude-desktop-bin` SHALL rename the newest ebuild to the remote PV and SHALL NOT rewrite the ebuild body. The download templates, `IUSE`, dependencies and install layout SHALL be unchanged aside from `${PV}` expansion at build time.

#### Scenario: Bump keeps the download templates

- **WHEN** apply bumps `claude-desktop-bin` from `20.3155.1` to `20.3155.2`
- **THEN** the new ebuild is `claude-desktop-bin-20.3155.2.ebuild` with the body of the old one
- **AND** `claude-desktop-bin-20.3155.1.ebuild` is not left as a second live ebuild
- **AND** the Manifest has a `DIST` line for each architecture's `claude-desktop_20.3155.2` download
