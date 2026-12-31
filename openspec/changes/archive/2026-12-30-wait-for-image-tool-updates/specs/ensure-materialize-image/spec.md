# Spec Delta

## ADDED Requirements

### Requirement: Tools that only the recorded image lists

A tool that the recorded image lists and this prepare does not need SHALL count as an image provider only when a rebuild of the image is expected. When none is expected, units that need the image SHALL neither wait for that tool nor fail because of it.

#### Scenario: Rebuild waits for a tool that no unit needs

- **WHEN** the recorded image lists overlay bun-bin, `update` has work for bun-bin and Autolith, and Autolith needs a newer SBCL than the image has
- **THEN** the final `docker build` does not start until bun-bin's gate has passed or bun-bin has failed
- **AND** when the gate passed, the image contains the new bun-bin

#### Scenario: Reused image does not wait

- **WHEN** the recorded image lists overlay bun-bin, `update` has work for bun-bin and Autolith, and the recorded image can be reused for Autolith
- **THEN** Autolith's materialize may start while bun-bin's gate is still running

#### Scenario: Failed tool and a reused image

- **WHEN** the recorded image can be reused for Autolith, and bun-bin, which only the record lists, fails and leaves changes in the overlay
- **THEN** Autolith runs with the reused image
- **AND** bun-bin fails with its own error

#### Scenario: Failed tool and a rebuild

- **WHEN** a rebuild is expected, and bun-bin, which only the record lists, fails and leaves changes in the overlay
- **THEN** ensure does not `docker build`
- **AND** each unit waiting for the image fails naming bun-bin and its changed paths

### Requirement: When a rebuild is expected

`update` SHALL decide before the first overlay change whether a rebuild is expected. It SHALL expect one when the recorded image cannot be reused for this prepare, by the same conditions that ensure uses, or when a tool that this prepare needs has work in this run. It SHALL NOT expect one when `MNDZ_MATERIALIZE_IMAGE` is set, unless a needed tool has work. A failed base check SHALL NOT make it expect one.

#### Scenario: Recorded image is gone

- **WHEN** Docker no longer has the image that `image.json` names
- **THEN** a rebuild is expected

#### Scenario: A needed tool is updated as well

- **WHEN** `update` has work for node-gyp, bun-bin and `dev-util/openspec`, openspec needs node-gyp but no Bun, and the recorded image lists bun-bin
- **THEN** the final `docker build` waits for node-gyp and for bun-bin

#### Scenario: Registry cannot be reached

- **WHEN** the base check is due, the registry request fails, and the recorded image meets every other condition for reuse
- **THEN** no rebuild is expected
- **AND** the failed check is reported once

## MODIFIED Requirements

### Requirement: Ensure runs only for full-path units that will mutate

When `update` has classified at least one DepsAndAssets unit as **full path** and that unit is eligible to mutate (admitted, or newly admitted after overlay wait-edge re-plan), the program SHALL ensure a product materialize image for the host CPU architecture before that unit’s language materialize starts. `list`, `outdated`, reuse-only `update`, and GitMv-only work SHALL NOT require an image with language toolchains or a `docker build` for one. The image that the Portage tools run in is specified by `portage-tools-container`. Missing `docker` on `PATH` when a full-path unit will mutate SHALL hard-fail those units (or the spine when no mutate has started) with status `1` and SHALL NOT run host `go`, `npm`, `bun`, `sbcl`, or `pycargoebuild` instead.

#### Scenario: Reuse-only skips ensure

- **WHEN** every DepsAndAssets unit that needs work is classified reuse
- **THEN** `update` does not ensure an image for toolchain floors
- **AND** a missing image is built again only for the Portage tools, as specified by `portage-tools-container`

#### Scenario: GitMv-only skips ensure

- **WHEN** the only needs-work package is `dev-lang/bun-bin` (`GitMvAndManifest`)
- **THEN** `update` does not require an image that contains any language toolchain

#### Scenario: No docker hard-fails full-path

- **WHEN** `update` will full-path materialize at least one unit and `docker` is not on `PATH`
- **THEN** those full-path units (or the command before their mutate) fail with status `1` and host language tools are not used instead

### Requirement: Image satisfies the union of previous and this prepare’s floors

The program SHALL treat the materialize image as satisfying a prepare when every toolchain that prepare will use for full-path work is present in the image at a version greater than or equal to that prepare’s maximum required floor (Go from `go.mod`, Node from `engines.node`, Bun from `engines.bun` / overlay bun-bin including hypothetical working-plan floors for withheld Bun consumers, Rust and SBCL from their existing plan floors) **and**, when this prepare’s recipe will emerge overlay `dev-lisp/qlot`, the recorded image provides overlay qlot at a version greater than or equal to the PV that recipe would emerge **and**, when this prepare’s recipe will emerge overlay `dev-build/node-gyp`, the recorded image provides overlay node-gyp at a version greater than or equal to the PV that recipe would emerge. **This prepare’s** needed floors SHALL be the maximum requirement of classified **full-path** PV units only, including withheld hypo-planned Bun consumers as specified above, and excluding units that can no longer run after an image provider failed, as specified by "Floors after a provider failure exclude units that cannot run". Reuse-path and GitMv units SHALL NOT contribute Go/Node/Bun/Rust/SBCL floors. The overlay qlot PV used for satisfy and for the recipe SHALL be the newest non-live overlay qlot ebuild (after qlot GitMv file work when that work must precede `docker build`). The overlay node-gyp PV used for satisfy and for the recipe SHALL be the newest non-live overlay node-gyp ebuild (after node-gyp file work when that work must precede `docker build`). Planned PVs of the same package that are not full-path in this prepare SHALL NOT raise language floors. When ensure must build, the resulting image SHALL satisfy the **union** of the previous image’s recorded satisfies (if any) and this prepare’s needed floors and qlot PV and node-gyp PV (monotonic; the program SHALL NOT drop a toolchain already paid for). In that union, a previously recorded overlay bun-bin, qlot or node-gyp SHALL count with the newest non-live version of that atom in the overlay that has a plain or testing KEYWORDS token for the host architecture, whether the recorded version is older or newer. When the overlay has no such version, the recorded version counts. The atom itself stays in the recipe. When that union already holds and the recorded image id still exists, ensure SHALL NOT `docker build` unless the image base freshness check finds a newer stage3 digest, as specified in this capability. When overlay qlot PV is newer than the recorded image’s qlot, or overlay node-gyp PV is newer than the recorded image’s node-gyp, ensure SHALL `docker build` even if language floors and generator identity would otherwise satisfy.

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

#### Scenario: Recorded overlay atom behind the overlay is raised

- **WHEN** `image.json` records overlay bun-bin `1.4.4`, the overlay’s newest non-live bun-bin is `1.5.0`, and ensure must build because Autolith needs a newer SBCL
- **THEN** the recipe emerges `>=dev-lang/bun-bin-1.5.0:0::mndz`
- **AND** the new sidecar records bun at `1.5.0`
- **AND** a later prepare whose only Bun floor is `1.5.0` does not `docker build` for it

#### Scenario: Newest version is not for this host

- **WHEN** the host is amd64, `image.json` records overlay bun-bin `1.4.4`, the overlay has bun-bin `1.4.6` with `~amd64` and `1.5.0` with only `~arm64`, no unit needs Bun, and ensure must build
- **THEN** the recipe emerges `>=dev-lang/bun-bin-1.4.6:0::mndz` and the build is not refused as unsatisfiable
- **AND** the new sidecar records bun at `1.4.6`

### Requirement: Image providers settle before docker build

An image provider is a selected overlay atom that the final image's recipe emerges (`dev-lang/bun-bin`, `dev-lisp/qlot`, `dev-build/node-gyp`) and that has work in this run, subject to "Tools that only the recorded image lists". Ensure SHALL NOT `docker build` the final image until every image provider has settled. A provider settles when its unit reaches an outcome. bun-bin, whose commit waits for ensure, settles when its gate passes or when it fails.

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

### Requirement: Image tool ebuilds matter only when an image is needed

`update` SHALL read the overlay ebuilds of the tools that the materialize image installs (`dev-lang/bun-bin`, `dev-lisp/qlot`, `dev-build/node-gyp`) for that image only when a unit of the run needs it, or when the image has to be built again for the Portage tools as specified by `portage-tools-container`. When such an image is needed and one of these ebuilds cannot be read, the command SHALL end with exit status `1` before any overlay change, with an error that names the path.

#### Scenario: No unit needs the image

- **WHEN** a `dev-build/node-gyp` ebuild has no read permission, and the only package that needs work is `dev-lang/deno-bin`, which needs no image, and Docker still has the recorded image
- **THEN** `dev-lang/deno-bin` is committed and pushed
- **AND** `dev-build/node-gyp` fails if it is selected

#### Scenario: A unit needs the image

- **WHEN** a `dev-build/node-gyp` ebuild has no read permission and `dev-util/opencode` needs the image
- **THEN** the command exits with status `1`, names the ebuild, and changes nothing in the overlay
