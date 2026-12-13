# Spec Delta

## ADDED Requirements

### Requirement: Image providers settle before docker build

An image provider is a selected overlay atom that the recipe emerges (`dev-lang/bun-bin`, `dev-lisp/qlot`, `dev-build/node-gyp`) and that has work in this run. Ensure SHALL NOT `docker build` the final image until every image provider has settled. A provider settles when its unit reaches an outcome. bun-bin, whose commit waits for ensure, settles when its gate passes or when it fails.

#### Scenario: node-gyp settles at its outcome

- **WHEN** node-gyp 13.2.0 needs work and the recipe will emerge overlay node-gyp
- **THEN** the final `docker build` does not start until node-gyp has committed or failed

#### Scenario: bun-bin settles when its gate passes

- **WHEN** bun-bin 1.4.6 has finished its rename, Manifest and package cache and its gate is still running
- **THEN** the final `docker build` does not start
- **AND** it may start once the gate passes, before bun-bin's signed commit

#### Scenario: Unrelated GitMv does not delay the image

- **WHEN** `dev-lang/deno-bin` needs GitMv work and the recipe does not emerge it
- **THEN** the final `docker build` does not wait for deno-bin

### Requirement: Failed image provider falls back to HEAD

When an image provider fails and its package directory and its package cache entries match `HEAD`, ensure SHALL proceed with that provider's newest non-live overlay version at `HEAD`. Units that wait for the image SHALL NOT fail because the provider failed. Each waiter's own floors, its own image result and its own gate decide its outcome.

#### Scenario: Held node-gyp does not fail Cargo, Go and Npm waiters

- **WHEN** node-gyp 13.2.0 fails its prefix gate, is held and rolled back to 13.1.0-r1, and cargo-update, dolt and openspec wait for the final image
- **THEN** ensure reuses or builds an image whose recipe emerges overlay node-gyp at 13.1.0-r1 or newer
- **AND** cargo-update, dolt and openspec run their own materialize and gate

#### Scenario: Held qlot does not fail Autolith

- **WHEN** qlot 1.8.5 fails its gate and is rolled back to 1.8.4, and Autolith waits for the final image
- **THEN** the recipe emerges overlay qlot at 1.8.4 or newer and Autolith runs

#### Scenario: Provider that failed before mutation

- **WHEN** node-gyp's bootstrap image or its atom closure fails before node-gyp changes any overlay file
- **THEN** ensure proceeds with node-gyp's version at `HEAD`

### Requirement: Floors after a provider failure exclude units that cannot run

When ensure runs after an image provider failed, this prepare's needed floors SHALL NOT include the failed provider's planned version, the failed provider's own full-path floors, or the floors of consumers withheld on it. The provider version used for satisfy and for the recipe SHALL be its newest non-live overlay version at `HEAD`.

#### Scenario: Held bun-bin drops hypothetical Bun floors

- **WHEN** bun-bin 1.4.6 fails its gate and is rolled back to 1.4.5, and opencode, withheld on bun-bin, had a hypothetical floor of Bun 1.4.6
- **THEN** opencode fails as a withheld consumer of a failed provider
- **AND** ensure's Bun floor does not include opencode's 1.4.6
- **AND** the recipe emerges `>=dev-lang/bun-bin-1.4.5:0::mndz`

#### Scenario: Held qlot uses the overlay version, not the planned one

- **WHEN** qlot was planned to move to 1.8.5 and fails, leaving 1.8.4 at `HEAD`
- **THEN** ensure's qlot version is 1.8.4

### Requirement: Dirty failed provider stops the image build

When an image provider fails and its package directory or package cache entries do not match `HEAD`, ensure SHALL NOT `docker build`. The units waiting for the image SHALL fail as specified by `update-apply` for units blocked by a dirty image provider.

#### Scenario: Hold could not roll back

- **WHEN** node-gyp's gate fails and its held entry cannot be saved, so 13.2.0 stays in the worktree
- **THEN** ensure does not `docker build`
- **AND** each unit waiting for the image fails naming node-gyp and its changed paths

### Requirement: Fallback to a provider's HEAD version is reported

When ensure proceeds after an image provider failed, the program SHALL log one warning per failed provider. The warning SHALL name the provider, the version that failed and the version at `HEAD` that ensure uses.

#### Scenario: node-gyp fallback warning

- **WHEN** node-gyp 13.2.0 was held and ensure proceeds with 13.1.0-r1
- **THEN** `update` logs one warning naming `dev-build/node-gyp`, `13.2.0` and `13.1.0-r1`

## MODIFIED Requirements

### Requirement: Overlay bun-bin is emergeable before docker build

When ensure will `docker build` a recipe that `emerge`s `dev-lang/bun-bin::mndz`, the program SHALL NOT start that `docker build` until the overlay bun-bin package directory on disk has:

1. a non-live ebuild whose version equals the PV in that recipe’s bun-bin atom and whose `SLOT` is `0` (the unversioned `/usr/bin/bun` provider), and
2. a package `Manifest` with DIST checksum entries for the distfile names that ebuild’s `SRC_URI` will fetch for the host architecture, and
3. package-scoped Portage `egencache` metadata for that ebuild as specified by `md5-cache`,

and until bun-bin, when it is an image provider, has settled as specified by "Image providers settle before docker build".

The recipe bun-bin atom SHALL be slot-qualified `:0` (latest unversioned bun). The image SHALL NOT be required to emerge bun-bin pin slots (`SLOT="${PV}"` other than `0`) solely so `bun install` can run. Independent GitMv packages that the image does not emerge (`dev-util/grok-build-bin`, `dev-lang/deno-bin`) SHALL NOT be required to finish before that `docker build`. Overlay bind SHALL remain the configured overlay worktree (read-only at build); the program SHALL NOT require the bun-bin signed overlay commit to exist before `docker build`.

#### Scenario: Docker waits on bun-bin Manifest

- **WHEN** ensure will emerge `>=dev-lang/bun-bin-1.4.0:0::mndz` and overlay bun-bin latest `SLOT="0"` ebuild has been added as `bun-bin-1.4.0.ebuild` but Manifest DIST lines are still `bun-bin-1.3.14-*`
- **THEN** `docker build` does not start until `ebuild … manifest` (and package `egencache`) for that ebuild have succeeded

#### Scenario: Docker waits on bun-bin's gate

- **WHEN** bun-bin `ebuild … manifest` and package `egencache` have succeeded for PV `1.4.0` and its gate has not finished
- **THEN** `docker build` does not start until the gate passes or bun-bin fails

#### Scenario: Pin slot is not required in the image

- **WHEN** overlay bun-bin has pin `1.3.14:1.3.14` and latest `1.4.2:0` and ensure will emerge overlay bun-bin for a full-path opencode unit
- **THEN** the recipe emerges the `:0` latest atom and does not require emerging the pin slot for `bun install`

#### Scenario: grok-build-bin does not gate docker

- **WHEN** ensure will emerge overlay bun-bin and `dev-util/grok-build-bin` also needs GitMv work
- **THEN** grok-build-bin phase-1 may overlap `docker build`
- **AND** docker is not required to wait on grok-build-bin Manifest or commit

#### Scenario: Commit is not required before docker

- **WHEN** bun-bin's gate has passed for latest `SLOT="0"` PV `1.4.0` and the signed overlay commit has not yet been created
- **THEN** ensure MAY `docker build` emerging `dev-lang/bun-bin-1.4.0:0::mndz` from the worktree bind

### Requirement: Image satisfies the union of previous and this prepare’s floors

The program SHALL treat the materialize image as satisfying a prepare when every toolchain that prepare will use for full-path work is present in the image at a version greater than or equal to that prepare’s maximum required floor (Go from `go.mod`, Node from `engines.node`, Bun from `engines.bun` / overlay bun-bin including hypothetical working-plan floors for withheld Bun consumers, Rust and SBCL from their existing plan floors) **and**, when this prepare’s recipe will emerge overlay `dev-lisp/qlot`, the recorded image provides overlay qlot at a version greater than or equal to the PV that recipe would emerge **and**, when this prepare’s recipe will emerge overlay `dev-build/node-gyp`, the recorded image provides overlay node-gyp at a version greater than or equal to the PV that recipe would emerge. **This prepare’s** needed floors SHALL be the maximum requirement of classified **full-path** PV units only, including withheld hypo-planned Bun consumers as specified above, and excluding units that can no longer run after an image provider failed, as specified by "Floors after a provider failure exclude units that cannot run". Reuse-path and GitMv units SHALL NOT contribute Go/Node/Bun/Rust/SBCL floors. The overlay qlot PV used for satisfy and for the recipe SHALL be the newest non-live overlay qlot ebuild (after qlot GitMv file work when that work must precede `docker build`). The overlay node-gyp PV used for satisfy and for the recipe SHALL be the newest non-live overlay node-gyp ebuild (after node-gyp file work when that work must precede `docker build`). Planned PVs of the same package that are not full-path in this prepare SHALL NOT raise language floors. When ensure must build, the resulting image SHALL satisfy the **union** of the previous image’s recorded satisfies (if any) and this prepare’s needed floors and qlot PV and node-gyp PV (monotonic; the program SHALL NOT drop a toolchain already paid for). In that union, a previously recorded version of overlay bun-bin, qlot or node-gyp SHALL count only up to the newest non-live version of that atom in the overlay; the atom itself stays in the recipe. When that union already holds and the recorded image id still exists, ensure SHALL NOT `docker build` unless the image base freshness check finds a newer stage3 digest, as specified in this capability. When overlay qlot PV is newer than the recorded image’s qlot, or overlay node-gyp PV is newer than the recorded image’s node-gyp, ensure SHALL `docker build` even if language floors and generator identity would otherwise satisfy.

#### Scenario: Already satisfies skips build

- **WHEN** `image.json` records Go 1.26.5 and this prepare’s full-path units need Go 1.26.4
- **THEN** ensure does not `docker build`

#### Scenario: First ralph-only run does not compile unused SBCL

- **WHEN** there is no previous image and this prepare’s full-path units are Bun-only
- **THEN** the built image is not required to include SBCL solely to preempt a later package
- **AND** a later prepare that needs SBCL may build again adding that toolchain

#### Scenario: Later prepare keeps prior Go

- **WHEN** the current image satisfies Go 1.26.5 and this prepare needs Bun 1.3 and not a newer Go
- **THEN** the image after ensure still provides Go at least 1.26.5

#### Scenario: Reuse sibling PV does not raise the floor

- **WHEN** a package has a full-path unit whose requirement is Go 1.24.0 and a reuse-path unit whose requirement is Go 1.26.5
- **THEN** this prepare’s Go floor is 1.24.0
- **AND** the generated recipe is not required to accept testing keywords solely for 1.26.5

#### Scenario: Newer overlay qlot rebuilds

- **WHEN** `image.json` records overlay qlot `1.8.4` and generator identity matches, language floors would satisfy, and overlay qlot’s newest non-live PV is `1.8.5`
- **THEN** ensure `docker build`s
- **AND** the new sidecar records qlot at least `1.8.5`

#### Scenario: Newer overlay node-gyp rebuilds

- **WHEN** `image.json` records overlay node-gyp `13.0.0` and generator identity matches, language floors would satisfy, and overlay node-gyp’s newest non-live PV is `13.0.1`
- **THEN** ensure `docker build`s
- **AND** the new sidecar records node-gyp at least `13.0.1`

#### Scenario: Recorded overlay atom above the overlay is capped

- **WHEN** `image.json` records overlay bun-bin `1.4.6`, the overlay’s newest non-live bun-bin is `1.4.5`, and ensure must build because the stage3 digest moved
- **THEN** the recipe emerges `>=dev-lang/bun-bin-1.4.5:0::mndz` and the build is not refused as unsatisfiable
- **AND** the new sidecar records bun at `1.4.5`

#### Scenario: Recorded overlay atom above the overlay still reuses

- **WHEN** `image.json` records overlay bun-bin `1.4.6`, the overlay’s newest non-live bun-bin is `1.4.5`, and every other floor and identity check passes
- **THEN** ensure does not `docker build`
