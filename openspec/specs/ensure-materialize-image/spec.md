# ensure-materialize-image Specification

## Purpose

When `update` will full-path materialize DepsAndAssets units, it ensures a host-architecture Gentoo Docker image that satisfies those units’ toolchain floors, without an operator `docker build` prerequisite and without host language-toolchain fallback.

## Requirements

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

### Requirement: Overlay qlot is emergeable before docker build

When ensure will `docker build` a recipe that `emerge`s `dev-lisp/qlot::mndz`, the program SHALL NOT start that `docker build` until the overlay qlot package directory on disk has:

1. a non-live ebuild whose version equals the PV in that recipe’s qlot atom, and
2. a package `Manifest` with DIST checksum entries for the distfile names that ebuild’s `SRC_URI` will fetch, and
3. package-scoped Portage `egencache` metadata for that ebuild as specified by `md5-cache`.

Independent GitMv packages that the image does not emerge SHALL NOT be required to finish before that `docker build`. Overlay bind SHALL remain the configured overlay worktree (read-only at build). The program SHALL NOT require the qlot signed overlay commit to exist before `docker build`. The program SHALL NOT withhold Autolith or other packages on qlot as an overlay wait-edge.

#### Scenario: Docker waits on qlot Manifest

- **WHEN** ensure will emerge `>=dev-lisp/qlot-1.8.5::mndz` and overlay qlot has been renamed to `qlot-1.8.5.ebuild` but Manifest DIST lines are still `qlot-1.8.4.tar.gz`
- **THEN** `docker build` does not start until `ebuild … manifest` (and package `egencache`) for that ebuild have succeeded

#### Scenario: qlot commit is not required before docker

- **WHEN** qlot `ebuild … manifest` and package `egencache` have succeeded for PV `1.8.5` and the signed overlay commit has not yet been created
- **THEN** ensure MAY `docker build` emerging `dev-lisp/qlot-1.8.5::mndz` from the worktree bind

### Requirement: Overlay node-gyp is emergeable before docker build

When ensure will `docker build` a recipe that `emerge`s `dev-build/node-gyp::mndz`, the program SHALL NOT start that `docker build` until the overlay node-gyp package directory on disk has:

1. a non-live ebuild whose version equals the PV in that recipe’s node-gyp atom, and
2. a package `Manifest` with DIST checksum entries for the distfile names that ebuild’s `SRC_URI` will fetch, and
3. package-scoped Portage `egencache` metadata for that ebuild as specified by `md5-cache`.

Independent GitMv packages that the image does not emerge SHALL NOT be required to finish before that `docker build`. Overlay bind SHALL remain the configured overlay worktree (read-only at build). The program SHALL NOT require the node-gyp signed overlay commit to exist before `docker build`. The program SHALL NOT withhold opencode, ralph-tui, or other packages on node-gyp as an overlay wait-edge.

#### Scenario: Docker waits on node-gyp Manifest

- **WHEN** ensure will emerge `>=dev-build/node-gyp-13.0.1::mndz` and overlay node-gyp has been rewritten to `node-gyp-13.0.1.ebuild` but Manifest DIST lines are still `node-gyp-13.0.0-*`
- **THEN** `docker build` does not start until `ebuild … manifest` (and package `egencache`) for that ebuild have succeeded

#### Scenario: node-gyp commit is not required before docker

- **WHEN** node-gyp `ebuild … manifest` and package `egencache` have succeeded for PV `13.0.1` and the signed overlay commit has not yet been created
- **THEN** ensure MAY `docker build` emerging `dev-build/node-gyp-13.0.1::mndz` from the worktree bind

### Requirement: This prepare’s floors include hypo-planned withheld Bun full-path units

When Bun consumers are withheld on a selected bun-bin that needs work, **this prepare’s** needed floors for the t0 ensure SHALL include classified **full-path** PV units from those consumers’ hypothetical working plans, even though those consumers are not yet admitted to mutate. Reuse-path and GitMv units still SHALL NOT contribute floors. The program SHALL NOT omit those Bun floors solely because the consumers are withheld.

#### Scenario: First ensure includes ralph hypo bun floor

- **WHEN** untargeted `update` withholds ralph-tui on bun-bin needs-work, ralph-tui’s hypothetical plan has a full-path unit requiring bun `1.4.0`, and a Go package is also full-path
- **THEN** t0 ensure’s bun floor is at least `1.4.0`
- **AND** the generated recipe emerges overlay bun-bin at that PV

### Requirement: Re-ensure after overlay wait-edge provider commit

After an overlay wait-edge provider in this run creates a successful signed overlay commit, the program SHALL NOT `docker build` again **solely** because that provider committed when t0 ensure already used the consumers’ hypothetical bun floors. If newly admitted consumers still need an image that does not satisfy their floors (for example `MNDZ_MATERIALIZE_IMAGE` inspect-only miss, or t0 ensure was skipped because no full-path unit existed yet), ensure SHALL run as specified for a prepare. Ensure failure or missing `docker` at that admit SHALL hard-fail the affected consumers and SHALL NOT roll back the provider’s overlay commit.

#### Scenario: Second ensure after bun-bin commit

- **WHEN** untargeted `update` commits a newer `dev-lang/bun-bin` and hypo-planned `dev-util/ralph-tui` needs full-path work whose Bun floor was already included in t0 ensure
- **THEN** ensure does not `docker build` again solely because bun-bin committed
- **AND** ralph-tui uses the t0 image after bun-bin’s signed overlay commit

#### Scenario: Failed re-ensure keeps bun-bin commit

- **WHEN** bun-bin has committed and ralph-tui full-path still needs a usable image that is missing
- **THEN** ralph-tui hard-fails
- **AND** the bun-bin overlay commit remains

#### Scenario: No second docker build after bun-bin commit

- **WHEN** t0 ensure already emerged overlay bun-bin `1.4.0` for hypo-planned ralph-tui full-path floors and bun-bin then commits `1.4.0`
- **THEN** ensure does not `docker build` again solely because bun-bin committed
- **AND** ralph-tui may start container materialize against that image after bun-bin’s signed commit

#### Scenario: Failed ensure after bun-bin commit keeps the commit

- **WHEN** bun-bin has committed and ralph-tui full-path still needs a usable image that is missing (`docker` not on `PATH` at admit)
- **THEN** ralph-tui hard-fails
- **AND** the bun-bin overlay commit remains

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

### Requirement: Generated Gentoo image; install order; no official tarballs

The program SHALL generate the Dockerfile (or equivalent build recipe) used by ensure. The image SHALL be Gentoo on the host CPU architecture. The generated `FROM` line SHALL name an official `gentoo/stage3` **glibc OpenRC** flavor tag mapped from the host machine (`uname -m`), pinned by the digest recorded for the image base (`gentoo/stage3:<tag>@sha256:<digest>`), not the Portage KEYWORDS token concatenated onto `gentoo/stage3:`. The program SHALL NOT use Hub tags `amd64` or `arm64` as `FROM`, SHALL NOT use `gentoo/stage3:latest` as the generated `FROM`, and SHALL NOT use systemd, musl, llvm, hardened, or desktop flavor tags for that `FROM`. Portage `package.accept_keywords` SHALL use the Gentoo KEYWORDS token for the host (`amd64`, `arm64`, `ppc64`, `riscv`, `s390`, `x86`, `arm`).

Before `docker build`, the program SHALL choose **one** Portage atom per needed toolchain by scanning the managed Gentoo tree (or overlay, for bun-bin) package directories: if a `-bin` package exists and has a host-arch ebuild whose version is greater than or equal to the floor (plain or tilde KEYWORDS), that `-bin` atom SHALL be used; otherwise the corresponding source package SHALL be used when it likewise has such an ebuild. The generated recipe SHALL `emerge` that single atom (`>=` the floor, or unversioned when the floor token is any-version). The recipe SHALL NOT trial-emerge a missing `-bin` package with a shell `||` fallback. A local binpkg of the chosen atom SHALL be preferred over compiling (`usepkg` / PKGDIR, then `getbinpkg` from the configured binhost, then compile). After a successful merge the build SHALL write a binpkg (`buildpkg`) into the image’s PKGDIR cache mount.

Every recipe `RUN` that invokes Portage (`emerge`, `getuto`, `eclean-pkg`, or `eclean-dist`) SHALL cache-mount all three of:

- `/var/cache/distfiles` with BuildKit cache id `mndz-materialize-distfiles`
- `/var/cache/binpkgs` with BuildKit cache id `mndz-materialize-binpkgs`
- `/var/cache/binhost` with BuildKit cache id `mndz-materialize-binhost`

Those ids SHALL stay stable across generator and recipe-text changes so a later rebuild can reuse the same caches. The program SHALL NOT bind-mount host filesystem paths as those three Portage directories during `docker build`. The program SHALL NOT install Go, Node, Bun, Rust, or SBCL from upstream official tarball/zip URLs as a substitute for Portage. Overlay ebuild KEYWORDS and BDEPEND/RDEPEND SHALL remain as specified by runtime-lanes and ecosystem capabilities; the image is not an overlay package. Image SBCL SHALL NOT enable `USE=source`. The generated image SHALL include `app-portage/gentoolkit` so `eclean-pkg` and `eclean-dist` are available for Portage cache prune as specified below.

When the chosen atom has no host-arch ebuild ≥ the floor with **plain** KEYWORDS, the recipe SHALL write package-level `package.accept_keywords` of the form `>=cat/pkg-VER::repo ~<keywords-token>` (`::gentoo` for tree toolchains, `::mndz` for overlay bun-bin) and SHALL NOT set whole-image `ACCEPT_KEYWORDS` to `~arch`. When a plain-visible ebuild already meets the floor, that line SHALL be omitted for that atom.

When generating a recipe, the program SHALL map host `uname -m` as follows:

| `uname -m` | KEYWORDS token | `FROM gentoo/stage3:` |
|------------|----------------|------------------------|
| `x86_64` | `amd64` | `amd64-openrc` |
| `aarch64` | `arm64` | `arm64-openrc` |
| `ppc64le` | `ppc64` | `ppc64le-openrc` |
| `riscv64` | `riscv` | `rv64_lp64d-openrc` |
| `s390x` | `s390` | `s390x-openrc` |
| `i686` or `i386` | `x86` | `i686-openrc` |
| `armv7l` | `arm` | `armv7a_hardfp-openrc` |
| `armv6l` | `arm` | `armv6j_hardfp-openrc` |

#### Scenario: Missing image is built by update

- **WHEN** full-path work needs an image and the default product tag is absent
- **THEN** `update` generates a recipe and `docker build`s it rather than telling the operator to run `docker build` as the only path

#### Scenario: No go.dev tarball

- **WHEN** ensure installs Go to meet a `go.mod` floor
- **THEN** that install is a Gentoo `dev-lang/go` or `go-bin` (binpkg or compile) and not a go.dev archive fetch

#### Scenario: amd64 recipe uses OpenRC flavor tag

- **WHEN** the host machine is `x86_64` and ensure generates a Dockerfile
- **THEN** the recipe `FROM` is `gentoo/stage3:amd64-openrc@sha256:<digest>` with the recorded base digest
- **AND** the recipe does not contain `FROM gentoo/stage3:amd64@` or `FROM gentoo/stage3:amd64 `

#### Scenario: KEYWORDS token is not the Hub tag

- **WHEN** the host machine is `ppc64le` and ensure generates a Dockerfile that installs overlay bun-bin
- **THEN** `FROM` names `gentoo/stage3:ppc64le-openrc` pinned by digest
- **AND** bun-bin `package.accept_keywords` uses `~ppc64`

#### Scenario: Testing SBCL floor is unmasked per-atom

- **WHEN** a full-path Sbcl unit’s floor is `2.6.6` and gentoo `dev-lisp/sbcl-2.6.6` is `~amd64` only (no `sbcl-bin` package)
- **THEN** the generated recipe emerges `>=dev-lisp/sbcl-2.6.6` once
- **AND** it contains `>=dev-lisp/sbcl-2.6.6::gentoo ~amd64`
- **AND** it does not contain a shell fallback `emerge` of `dev-lisp/sbcl-bin`

#### Scenario: rust-bin is preferred when only testing meets the floor

- **WHEN** the Rust floor is `1.88.0`, `dev-lang/rust-bin` has a host-arch ebuild ≥ that floor keyworded only `~amd64`, and `dev-lang/rust` has a plain `amd64` ebuild ≥ that floor
- **THEN** the recipe emerges `dev-lang/rust-bin` (not `dev-lang/rust`)
- **AND** it writes `>=dev-lang/rust-bin-<floor>::gentoo ~amd64`

#### Scenario: Image SBCL has no source USE

- **WHEN** the recipe emerges `dev-lisp/sbcl` to meet a floor
- **THEN** that atom does not enable `USE=source`

#### Scenario: Portage RUNs share three stable cache ids

- **WHEN** ensure generates a Dockerfile that emerges at least one toolchain
- **THEN** each Portage `RUN` cache-mounts `/var/cache/distfiles` with id `mndz-materialize-distfiles`, `/var/cache/binpkgs` with id `mndz-materialize-binpkgs`, and `/var/cache/binhost` with id `mndz-materialize-binhost`
- **AND** the recipe emerges `app-portage/gentoolkit`

### Requirement: Prune Portage caches after union toolchain install

When default-tag ensure `docker build`s, the generated recipe SHALL, **after** every toolchain and overlay-atom emerge step for that image, run `eclean-pkg --deep` and `eclean-dist --deep` in a Portage `RUN` that uses the same three cache mounts specified for emerge. That prune `RUN` SHALL report the sizes of `/var/cache/binhost`, `/var/cache/binpkgs`, and `/var/cache/distfiles` before and after those `eclean` commands (for example `du -sh` of each). The program SHALL NOT pass `--package-names` to `eclean-pkg`. Failure of that prune `RUN` SHALL fail ensure (the image is not recorded as satisfying the prepare).

The recipe SHALL NOT run `eclean-pkg --deep` or `eclean-dist --deep` before the first emerge of that build, and SHALL NOT run them at the end of an intermediate toolchain `RUN` while later toolchains in the same recipe have not yet been emerged. When ensure skips `docker build` (union already satisfies), the program SHALL NOT run those `eclean` commands. When `MNDZ_MATERIALIZE_IMAGE` is set, the program SHALL NOT run them. The program SHALL NOT run `docker builder prune` to reclaim Portage caches.

#### Scenario: Successful default-tag build prunes after toolchains

- **WHEN** ensure `docker build`s the default tag for a union that includes Go and SBCL
- **THEN** the generated recipe runs `eclean-pkg --deep` and `eclean-dist --deep` after those toolchain emerge steps
- **AND** that prune step cache-mounts the same three Portage cache ids as the emerge steps
- **AND** it does not pass `--package-names` to `eclean-pkg`

#### Scenario: Prune is not at the start of the build

- **WHEN** ensure generates a Dockerfile
- **THEN** `eclean-pkg --deep` and `eclean-dist --deep` do not appear before the first `emerge` in that recipe

#### Scenario: Satisfies skip does not prune caches

- **WHEN** `image.json` already satisfies this prepare and ensure does not `docker build`
- **THEN** the program does not run `eclean-pkg` or `eclean-dist`

#### Scenario: Override tag does not prune caches

- **WHEN** `MNDZ_MATERIALIZE_IMAGE` is set to a non-empty tag
- **THEN** the program does not run `eclean-pkg` or `eclean-dist` against BuildKit Portage caches

#### Scenario: Failed prune fails ensure

- **WHEN** default-tag `docker build` reaches the prune step and that step fails
- **THEN** ensure fails
- **AND** the sidecar is not recorded as a successful satisfy for this prepare

### Requirement: Unmapped host architecture fails before docker build

When ensure will generate and `docker build` the default product tag, and the host `uname -m` is not in the mapping table, the program SHALL hard-fail those full-path units (or the command before their mutate) with status `1` **before** `docker build`. The error SHALL name the host machine arch. The program SHALL NOT emit `FROM gentoo/stage3:` plus the raw `uname -m` or KEYWORDS token as a substitute tag, and SHALL NOT run host `go`, `npm`, `bun`, `sbcl`, or `pycargoebuild` instead. When `MNDZ_MATERIALIZE_IMAGE` is set to a non-empty override, this mapping miss SHALL NOT by itself fail: override remains inspect-only as already specified.

#### Scenario: sparc full-path hard-fails without docker build

- **WHEN** `update` will full-path materialize at least one unit, `MNDZ_MATERIALIZE_IMAGE` is unset, and the host `uname -m` is `sparc64`
- **THEN** ensure fails with status `1` before `docker build`
- **AND** the error names `sparc64`
- **AND** host language tools are not used instead

#### Scenario: Override on unmapped arch does not generate

- **WHEN** `MNDZ_MATERIALIZE_IMAGE` is `example/materialize:ci`, that image is usable, and the host `uname -m` is `sparc64`
- **THEN** the program does not `docker build`
- **AND** it does not fail solely because `sparc64` has no official stage3 flavor

### Requirement: Generator identity mismatch is a miss

The program SHALL treat the sidecar as not satisfying a prepare when the recorded generator identity is missing or does not equal the identity of the current recipe generator, even if recorded floors would otherwise satisfy and the recorded image id still exists. In that case ensure SHALL `docker build` (unless an override tag is set, in which case override inspect-only rules apply). After a successful default-tag build, the sidecar SHALL record the current generator identity.

#### Scenario: Old generator rebuilds despite floors

- **WHEN** `image.json` records floors that would satisfy this prepare and an image id that still exists, but the recorded generator identity is not the current generator
- **THEN** ensure `docker build`s a new default-tag image
- **AND** the new sidecar records the current generator identity

### Requirement: Bun in the image is overlay bun-bin only

When ensure must provide Bun, the image SHALL install `dev-lang/bun-bin::mndz` from the configured overlay (bind-mounted or otherwise visible to the build without copying the overlay git tree into an image layer as the package source). Portage in the build SHALL write distfiles and binpkgs to image cache locations, not into the overlay work tree. When that overlay atom is not plain-visible on the host architecture, the build SHALL write package-level `package.accept_keywords` of the form `>=dev-lang/bun-bin-<pv>:0::mndz ~<keywords-token>` and SHALL NOT set whole-image `ACCEPT_KEYWORDS` to `~arch` solely to install bun-bin. The PV in that atom SHALL be the bun floor for this prepare (hypothetical remote when bun-bin is selected and needs work), slot-qualified `:0`.

#### Scenario: Ralph uses overlay bun-bin in the image

- **WHEN** ensure runs for full-path ralph-tui whose hypothetical bun floor is overlay bun-bin `1.4.0` after bun-bin Manifest regeneration
- **THEN** the image Bun comes from emerging `dev-lang/bun-bin::mndz` at PV `1.4.0` from the overlay worktree bind
- **AND** the overlay git tree is not used as Portage DISTDIR or PKGDIR

#### Scenario: bun-bin accept_keywords names repo and version

- **WHEN** the host machine is `x86_64` and ensure installs overlay bun-bin at PV `1.2.21` that is testing-keyworded
- **THEN** the recipe contains `>=dev-lang/bun-bin-1.2.21:0::mndz ~amd64`

### Requirement: Qlot in the image is overlay qlot only

When the generated recipe emerges SBCL to meet a floor, it SHALL also install `dev-lisp/qlot::mndz` from the configured overlay (bind-mounted read-only, same style as bun-bin). The PV SHALL be the newest non-live overlay qlot ebuild (after any qlot GitMv file work required before that `docker build`). The recipe SHALL NOT fetch `https://beta.quicklisp.org/quicklisp.lisp` or run Quicklisp quickstart into `/home/builder/quicklisp`. The qlot `emerge` SHALL be a separate overlay-bind `RUN` after `ENV SBCL_HOME` / `ENV SBCL_SOURCE_ROOT` and before later node/go/bun layers. When that overlay atom is not plain-visible on the host architecture, the build SHALL write package-level `package.accept_keywords` of the form `>=dev-lisp/qlot-<pv>::mndz ~<keywords-token>` and SHALL NOT set whole-image `ACCEPT_KEYWORDS` to `~arch` solely to install qlot. A bun-only (or otherwise SBCL-less) recipe SHALL NOT be required to emerge qlot.

#### Scenario: SBCL recipe emerges overlay qlot

- **WHEN** the host machine is `x86_64` and the recipe emerges `dev-lisp/sbcl` and overlay qlot’s newest non-live PV is `1.8.4` keyworded `~amd64`
- **THEN** the recipe contains `>=dev-lisp/qlot-1.8.4::mndz`
- **AND** it contains `>=dev-lisp/qlot-1.8.4::mndz ~amd64`
- **AND** those emerge lines appear after `ENV SBCL_HOME=`
- **AND** the recipe does not fetch `beta.quicklisp.org`

#### Scenario: bun-only recipe omits qlot

- **WHEN** there is no previous image and this prepare’s full-path units are Bun-only
- **THEN** the generated recipe is not required to emerge `dev-lisp/qlot`

### Requirement: Node-gyp in the image is overlay node-gyp when bun or node is needed

When the generated recipe emerges overlay bun-bin **or** Gentoo Node to meet a floor, it SHALL also install `dev-build/node-gyp::mndz` from the configured overlay (bind-mounted read-only, same style as bun-bin and qlot). The PV SHALL be the newest non-live overlay node-gyp ebuild (after any node-gyp file work required before that `docker build`). The node-gyp `emerge` SHALL be a separate overlay-bind `RUN` after the Node layer and before later go/bun layers. When that overlay atom is not plain-visible on the host architecture, the build SHALL write package-level `package.accept_keywords` of the form `>=dev-build/node-gyp-<pv>::mndz ~<keywords-token>` and SHALL NOT set whole-image `ACCEPT_KEYWORDS` to `~arch` solely to install node-gyp. A recipe with neither bun nor node floors SHALL NOT be required to emerge node-gyp.

#### Scenario: Bun recipe emerges overlay node-gyp after node

- **WHEN** the host machine is `x86_64` and the recipe emerges overlay bun-bin and overlay node-gyp’s newest non-live PV is `13.0.0` keyworded `~amd64`
- **THEN** the recipe contains `>=dev-build/node-gyp-13.0.0::mndz`
- **AND** those emerge lines appear after the Node install `RUN`
- **AND** they appear before the bun-bin install `RUN`

#### Scenario: Go-only recipe omits node-gyp

- **WHEN** there is no previous image and this prepare’s full-path units are Go-only
- **THEN** the generated recipe is not required to emerge `dev-build/node-gyp`

### Requirement: Unsatisfiable toolchain floor hard-fails before docker build

When ensure will generate the default product tag and a needed toolchain floor has no host-arch ebuild (plain or tilde) in either the `-bin` package or the source package that meets the floor, the program SHALL hard-fail those full-path units (or the command before their mutate) with status `1` **before** `docker build`. The program SHALL NOT emit a recipe that trial-emerges a missing package, and SHALL NOT run host `go`, `npm`, `bun`, `sbcl`, or `pycargoebuild` instead. Override-tag inspect-only rules remain as already specified.

#### Scenario: No SBCL ebuild meets the floor

- **WHEN** a full-path Sbcl unit’s floor is `2.7.0` and gentoo has no `dev-lisp/sbcl` or `sbcl-bin` host-arch ebuild ≥ `2.7.0`
- **THEN** ensure fails with status `1` before `docker build`
- **AND** host language tools are not used instead

### Requirement: Sidecar records the one current image

When the check/cache XDG layout applies, the program SHALL store materialize image metadata under `${XDG_CACHE_HOME}/mndz/overlay-manager/materialize` when `XDG_CACHE_HOME` is set and non-empty, and under `${HOME}/.cache/mndz/overlay-manager/materialize` otherwise. That directory SHALL contain a file named `image.json` describing the current image (at least image id, satisfies floors, generator identity, built-at, the managed tree commit the image was built from, the stage3 base digest, and the time of the last successful base freshness check) and the last generated `Dockerfile` (or equivalent recipe) that produced it. The program SHALL NOT keep a catalog of previous image ids as required state.

#### Scenario: Default sidecar path

- **WHEN** `XDG_CACHE_HOME` is unset, `HOME` is `/home/op`, and ensure writes metadata
- **THEN** files are stored under `/home/op/.cache/mndz/overlay-manager/materialize/` including `image.json`

#### Scenario: Sidecar records tree and base

- **WHEN** ensure builds an image from managed tree commit `C` and stage3 digest `D`
- **THEN** `image.json` records `C`, `D`, and the base check time

### Requirement: Prune previous image after a successful mutate run

After `update` mutate finishes successfully enough to tear down the run workspace, if ensure replaced the product image, the program SHALL remove the previous product image id if nothing still uses it, then remove dangling images (`docker image prune` without deleting all unused tagged images). The program SHALL NOT run `docker image prune -a` or `docker builder prune` as part of ensure. The program SHALL NOT delete an image in the middle of mutate while other units may still `docker run` the previous id. The program SHALL NOT `docker rmi` a tag named only by a non-empty `MNDZ_MATERIALIZE_IMAGE` override the CLI did not build in this run.

#### Scenario: Successful ensure does not prune -a

- **WHEN** ensure built a new default-tag image and mutate completes
- **THEN** the previous default-tag image id may be removed if unused
- **AND** other tagged images on the daemon are not removed solely by a prune-all

#### Scenario: Override tag is not deleted

- **WHEN** `MNDZ_MATERIALIZE_IMAGE` names a tag the operator set
- **THEN** ensure does not `docker rmi` that tag

### Requirement: Override tag is inspect-only

When `MNDZ_MATERIALIZE_IMAGE` is set to a non-empty image tag, the program SHALL use that tag for `docker run` / inspect and SHALL NOT `docker build` or `docker rmi` it. If that image is missing or does not satisfy this prepare’s floors, those full-path units SHALL hard-fail.

#### Scenario: Override missing image hard-fails

- **WHEN** `MNDZ_MATERIALIZE_IMAGE` is `example/materialize:ci` and that image is not usable
- **THEN** full-path units fail
- **AND** the program does not `docker build` `example/materialize:ci`

### Requirement: Conservative free space before docker build

When ensure will `docker build`, the program SHALL hard-fail before starting that build if free space on the filesystems that back **image layers** and **BuildKit cache** is below a conservative bound for the work that build will run. The program SHALL discover those directories from live Docker and, when needed, containerd configuration (Docker data-root and, when the containerd snapshotter holds image layers, containerd’s data root including a non-empty snapshotter `root_path`). When image layers are in a containerd instance that is not the engine-bundled one, BuildKit cache SHALL be treated as residing with those layers on containerd’s data root, not on the Docker data-root. The program SHALL NOT treat a hardcoded docker data directory as the image store, SHALL NOT fall back to a path literal when discovery fails, and SHALL NOT charge the overlay bind-mount used as a read-only build context. Paths that share a filesystem SHALL use one **combined** bound (first full image versus adding one toolchain). Distinct filesystems SHALL use **role** bounds (layers versus cache) for that same first-image versus add-toolchain distinction; the program SHALL hard-fail if **either** distinct volume is short. The program SHALL NOT attempt to subtract BuildKit cache hit-rate. When `image.json` already satisfies and no build will run, this check SHALL NOT fail the run solely for image-build space.

When Docker’s storage driver is the containerd snapshotter and containerd is not the engine-bundled instance (layers are not under the Docker data-root), and the program cannot resolve containerd’s data root from configuration, ensure SHALL hard-fail before `docker build` with a message that the image store could not be resolved. That message SHALL NOT be a free-space line. The program SHALL NOT contact the containerd gRPC socket for this gate.

When the gate fails for insufficient space and layer and cache paths are on distinct filesystems, the error SHALL name both probed paths, their roles (image layers versus build cache), and free versus need for each. When they share a filesystem, the error SHALL name that path and the combined free versus need.

#### Scenario: Satisfies skips image disk gate

- **WHEN** the current image already satisfies this prepare
- **THEN** `update` does not hard-fail solely because Docker storage would be tight for a hypothetical full rebuild

#### Scenario: First build fails early on tiny disk

- **WHEN** there is no image, this prepare needs a full-path image, Docker keeps image layers and BuildKit cache on one filesystem, and that filesystem’s free space is below the combined first-image bound
- **THEN** ensure hard-fails before `docker build`
- **AND** the error names that storage path and free versus need

#### Scenario: Split store fails on the cache filesystem

- **WHEN** ensure will `docker build` a first materialize image, image layers and BuildKit cache are on distinct filesystems, the layer filesystem has at least the first-image layer bound free, and the cache filesystem is below the first-image cache bound
- **THEN** ensure hard-fails before `docker build`
- **AND** the error names both paths and roles

#### Scenario: Split store fails on the layer filesystem

- **WHEN** ensure will `docker build` a first materialize image, image layers and BuildKit cache are on distinct filesystems, the cache filesystem has at least the first-image cache bound free, and the layer filesystem is below the first-image layer bound
- **THEN** ensure hard-fails before `docker build`
- **AND** the error names both paths and roles

#### Scenario: Overlay bind is not an image-storage volume

- **WHEN** ensure will `docker build`, Docker/containerd storage filesystems have enough free space, and the overlay tree is on a distinct filesystem with very little free space
- **THEN** ensure does not hard-fail solely because the overlay path is tight

#### Scenario: Unresolved snapshotter image store fails closed

- **WHEN** ensure will `docker build`, Docker uses the containerd snapshotter with a containerd instance that does not keep image layers under the Docker data-root, and containerd’s data root cannot be resolved from configuration
- **THEN** ensure hard-fails before `docker build`
- **AND** the error states that the image store could not be resolved
- **AND** the program does not `docker build`

#### Scenario: System containerd keeps cache with layers

- **WHEN** ensure will `docker build`, Docker uses the containerd snapshotter with a containerd instance that is not the engine-bundled one, containerd’s data root has at least the combined bound free, and the Docker data-root is on a distinct filesystem below the cache bound
- **THEN** ensure does not hard-fail for image-build space
- **AND** the probed path is containerd’s data root with the combined bound

### Requirement: Image SBCL locates its core without a login shell

When the generated recipe emerges SBCL to meet a floor, it SHALL set image environment `SBCL_HOME` to `/usr/<libdir>/sbcl` and `SBCL_SOURCE_ROOT` to `/usr/<libdir>/sbcl/src`. `<libdir>` SHALL be `lib64` when the host KEYWORDS token is `amd64`, `arm64`, `ppc64`, `riscv`, or `s390`, and `lib` when the token is `x86` or `arm`. Those environment settings SHALL take effect after the sbcl emerge step and before any recipe step that invokes `sbcl`. The recipe SHALL NOT rely on a login shell or `/etc/profile` to publish `SBCL_HOME`. Image SBCL SHALL still not enable `USE=source`.

#### Scenario: amd64 recipe exports lib64 SBCL_HOME

- **WHEN** the host machine is `x86_64` and the recipe emerges `dev-lisp/sbcl`
- **THEN** the recipe contains `ENV SBCL_HOME=/usr/lib64/sbcl`
- **AND** it contains `ENV SBCL_SOURCE_ROOT=/usr/lib64/sbcl/src`
- **AND** those `ENV` lines appear before the recipe invokes `sbcl`

#### Scenario: x86 recipe exports lib SBCL_HOME

- **WHEN** the host machine is `i686` and the recipe emerges `dev-lisp/sbcl`
- **THEN** the recipe contains `ENV SBCL_HOME=/usr/lib/sbcl`
- **AND** it contains `ENV SBCL_SOURCE_ROOT=/usr/lib/sbcl/src`

#### Scenario: bun-only recipe omits SBCL_HOME

- **WHEN** there is no previous image and this prepare’s full-path units are Bun-only
- **THEN** the generated recipe is not required to set `SBCL_HOME` solely because SBCL is unused

### Requirement: Cargo rust image floor uses the planned tag snapshot

When ensure computes this prepare’s Rust floor from a classified full-path `DepsAndAssets Cargo` unit, it SHALL use that PV’s planned tag-floor snapshot from `cargo-crates-assets`. An explicit complete tag-floor absence SHALL NOT contribute a rust floor token of `0.0.0`. Incomplete tag coverage SHALL NOT reach ensure as a selected full-path unit. Donor, template, and post-fetch harvest floors SHALL NOT replace the planned tag snapshot for image-floor planning.

#### Scenario: Declared tag floor feeds ensure

- **WHEN** a full-path Cargo unit’s planned tag floor is `1.91.0`
- **THEN** this prepare’s Rust floor is at least `1.91.0`

#### Scenario: Selection fallback does not become an image floor

- **WHEN** a full-path Cargo unit’s tag snapshot is explicit absence and candidate selection used `0.0.0`
- **THEN** ensure does not treat `0.0.0` as a required Rust image floor for that unit

### Requirement: Uv image installs Python, Rust, and uv

When a full-path Uv unit needs the materialize image, the recipe SHALL emerge the chosen `dev-lang/python` slot, Rust, and `dev-python/uv` from Portage. Rust SHALL be emerged before `dev-python/uv`. The recipe SHALL NOT install CPython or uv from upstream tarball or zip URLs. Packing SHALL use the image `uv` and the image Python interpreter.

#### Scenario: Portage supplies the Uv toolchain

- **WHEN** the recipe is generated for a Uv floor that needs Python `3.14`
- **THEN** the recipe emerges `dev-lang/python` slot `3.14`, Rust, and `dev-python/uv`
- **AND** Rust is emerged before `dev-python/uv`
- **AND** the recipe does not download a CPython or uv tarball from an upstream project URL

#### Scenario: Packing uses the image interpreter

- **WHEN** full-path Uv packing runs in the image
- **THEN** it invokes the image `uv` with the emerged Python interpreter

### Requirement: Pdm image installs Python and pdm

When a full-path Pdm unit needs the materialize image, the recipe SHALL emerge the chosen `dev-lang/python` slot and `dev-python/pdm` from Portage. That unit SHALL NOT add Rust or `dev-python/uv` to the image. The recipe SHALL NOT install CPython or pdm from an upstream tarball. When `dev-python/pdm` is not plain-visible on the host architecture, the recipe SHALL write a package-level `package.accept_keywords` entry for it and SHALL NOT set whole-image `ACCEPT_KEYWORDS` to `~arch`.

#### Scenario: Portage supplies the Pdm toolchain

- **WHEN** the recipe is generated for a Pdm floor that needs Python `3.12`
- **THEN** the recipe emerges `dev-lang/python` slot `3.12` and `dev-python/pdm`
- **AND** the recipe does not emerge Rust or `dev-python/uv` for that unit
- **AND** the recipe does not download a CPython or pdm tarball from an upstream project URL

#### Scenario: Host interpreter is not the image slot

- **WHEN** the chosen slot is `3.12` and the host has no Python `3.12` interpreter
- **THEN** the recipe still emerges `dev-lang/python` slot `3.12`

#### Scenario: Testing keywords stay on the pdm atom

- **WHEN** the `dev-python/pdm` ebuild that meets the floor is not plain-visible
- **THEN** the recipe writes package-level `package.accept_keywords` for `dev-python/pdm`
- **AND** the recipe does not set whole-image `ACCEPT_KEYWORDS` to `~arch`

### Requirement: Pdm emerge accepts dependency keywords

When `dev-python/pdm` is not plain-visible, the pdm emerge SHALL pass `--autounmask=y --autounmask-continue=y`. Keyword-masked dependencies of that emerge SHALL be accepted at package level inside the image.

#### Scenario: Dependency keywords stay package-level

- **WHEN** the `dev-python/pdm` ebuild that meets the floor is not plain-visible
- **THEN** the pdm emerge passes `--autounmask=y --autounmask-continue=y`
- **AND** the recipe does not set whole-image `ACCEPT_KEYWORDS` to `~arch`

### Requirement: Overlay emerge mounts the worktree at a fixed path

When the generated recipe emerges `dev-lang/bun-bin::mndz`, `dev-lisp/qlot::mndz`, or `dev-build/node-gyp::mndz`, that atom's emerge `RUN` SHALL mount the configured overlay worktree read-only at `/var/db/repos/mndz` from the overlay build context. The rendered recipe SHALL use that container path as the mount target. A recipe that emerges none of those atoms SHALL NOT mount `/var/db/repos/mndz`.

#### Scenario: Qlot, node-gyp, and bun RUNs use the fixed path

- **WHEN** the recipe emerges overlay qlot, overlay node-gyp, and overlay bun-bin
- **THEN** each of those emerge `RUN`s mounts the overlay build context read-only at `/var/db/repos/mndz`

#### Scenario: Go-only recipe does not mount the overlay path

- **WHEN** the recipe emerges no overlay atom
- **THEN** the rendered recipe does not mount `/var/db/repos/mndz`

### Requirement: mndz repos.conf lasts only for the overlay emerge RUN

That overlay emerge `RUN` SHALL see a `[mndz]` repos.conf section with `location = /var/db/repos/mndz`, `master = gentoo`, and `auto-sync = no`, for the duration of the `RUN`. The finished image SHALL NOT contain `/etc/portage/repos.conf/mndz.conf`. The recipe SHALL still write package-level `package.accept_keywords` for an overlay atom that is not plain-visible.

#### Scenario: Qlot RUN sees the section and does not bake the file

- **WHEN** the recipe emerges overlay qlot and keyword-accepts that atom
- **THEN** the qlot emerge `RUN` bind-mounts a repos.conf file onto `/etc/portage/repos.conf/mndz.conf`
- **AND** that file contains `location = /var/db/repos/mndz`, `master = gentoo`, and `auto-sync = no`
- **AND** the recipe does not write `/etc/portage/repos.conf/mndz.conf` by shell redirection
- **AND** the recipe still contains that atom's `package.accept_keywords` line

#### Scenario: Recipe with no overlay atom omits the section

- **WHEN** the recipe emerges no overlay atom
- **THEN** the rendered recipe contains no `[mndz]` section

### Requirement: Non-overlay build RUNs do not see mndz

A recipe `RUN` that does not emerge an overlay atom SHALL NOT mount `/var/db/repos/mndz` and SHALL NOT mount a `[mndz]` repos.conf section. The base image `RUN`, the Rust `RUN` that emerges `app-portage/pycargoebuild`, other Gentoo toolchain `RUN`s, and the Portage cache prune `RUN` are such `RUN`s.

#### Scenario: pycargoebuild RUN stays clear of mndz

- **WHEN** the recipe emerges `app-portage/pycargoebuild` and also emerges overlay qlot
- **THEN** the `pycargoebuild` emerge `RUN` does not mount `/var/db/repos/mndz`
- **AND** that `RUN` does not mount `/etc/portage/repos.conf/mndz.conf`
- **AND** the qlot emerge `RUN` mounts both

### Requirement: Generated image provides GNU time

The generated recipe SHALL install `sys-process/time` in the base Portage step so that `/usr/bin/time` in the image is GNU Time. The recipe generator identity SHALL change with this addition, so an image recorded by an earlier generator is a miss and is rebuilt.

#### Scenario: Recipe installs time

- **WHEN** ensure generates a Dockerfile for the default product tag
- **THEN** the base Portage `RUN` emerges `sys-process/time`

#### Scenario: Pre-time image is rebuilt

- **WHEN** the sidecar records an image built by the previous generator identity
- **THEN** ensure treats it as a miss and builds the default tag again

### Requirement: Materialize session requires GNU time when recording

When run metrics are recording and a materialize container session starts, the program SHALL verify that `/usr/bin/time` inside the container is GNU Time, once per session. If it is not, that unit SHALL hard-fail with an error naming the image and `--no-metrics`. With `--no-metrics` this check SHALL NOT run.

#### Scenario: Override image without time

- **WHEN** `MNDZ_MATERIALIZE_IMAGE` names an image that lacks GNU time and `update` full-path materializes a unit with metrics on
- **THEN** that unit hard-fails with an error naming the image and `--no-metrics`
- **AND** the program does not `docker build` the override tag

#### Scenario: Opt-out skips the check

- **WHEN** the same override image is used with `update --no-metrics`
- **THEN** the session does not fail for lack of GNU time

### Requirement: Image builds read the managed tree

Each recipe `RUN` that invokes Portage SHALL bind the managed Gentoo tree read-only at `/var/db/repos/gentoo` from a build context that excludes the tree's git metadata. The recipe SHALL NOT run `emerge-webrsync` or another tree sync, and the built image SHALL NOT contain a Gentoo tree at `/var/db/repos/gentoo`.

#### Scenario: No baked tree

- **WHEN** ensure builds the materialize image
- **THEN** the generated recipe contains no `emerge-webrsync`
- **AND** a container from the built image without a bind has no ebuilds under `/var/db/repos/gentoo`

#### Scenario: Build sees the planning tree

- **WHEN** ensure chose atoms from managed tree commit `C`
- **THEN** every Portage `RUN` in that build resolves against commit `C`

#### Scenario: Git metadata stays out of the build

- **WHEN** ensure builds with the managed tree as a build context
- **THEN** the tree's `.git` directory is not sent to the builder

### Requirement: Base step updates the world set

The recipe's base step SHALL run `emerge --update --deep --newuse @world` after upgrading Portage and before any toolchain step, so every built image has the base packages current with the managed tree commit it was built from.

#### Scenario: Stale stage3 packages are updated

- **WHEN** the stage3 base ships `net-misc/curl` older than the version in the managed tree
- **THEN** the built image has the managed tree's `net-misc/curl` version

### Requirement: Tree changes alone do not trigger a build

Ensure SHALL NOT `docker build` solely because the managed tree commit differs from the one recorded in `image.json`. When ensure does build for another reason, the build SHALL use the current managed tree commit.

#### Scenario: Synced tree leaves a satisfying image

- **WHEN** the managed tree moved to a new commit, the recorded image satisfies this prepare's floors, and the base check is not due
- **THEN** ensure does not `docker build`

### Requirement: Configurable base check interval

The program SHALL read optional config key `materialize-base-check-interval` as a human duration with the same syntax as `check-cache-ttl`, defaulting to three days. Invalid durations SHALL fail configuration load.

#### Scenario: Default interval

- **WHEN** config omits `materialize-base-check-interval`
- **THEN** the base freshness check is due three days after the last successful check

### Requirement: Base freshness check

When ensure runs for the default tag and the base check is due, the program SHALL read the current digest of the `gentoo/stage3` tag from the registry without pulling the image. A different digest SHALL make ensure `docker build` with the new digest. The same digest SHALL record a successful check without building. A failed check SHALL keep the image, warn, and leave the check due.

#### Scenario: Newer stage3 rebuilds

- **WHEN** the base check is due and the registry digest for `amd64-openrc` differs from the recorded digest
- **THEN** ensure builds a new image from the new digest even though floors are satisfied
- **AND** the new sidecar records the new digest

#### Scenario: Same stage3 resets the timer

- **WHEN** the base check is due and the registry digest equals the recorded digest
- **THEN** ensure does not build and records the check time, so the next check is due one interval later

#### Scenario: Registry unreachable

- **WHEN** the base check is due and the registry request fails
- **THEN** ensure keeps the current image, logs a warning, and the check remains due for the next run

#### Scenario: Override tag skips the check

- **WHEN** `MNDZ_MATERIALIZE_IMAGE` is set
- **THEN** the program does not run the base freshness check

### Requirement: Base-only image for Portage tools

When the Portage tools container needs an image and none is recorded, ensure SHALL build an image with no toolchains (stage3, base step, managed tree bound) and record it as the current image with empty satisfied floors. A later prepare that needs toolchains SHALL build on that image as for any union.

#### Scenario: GitMv-only update on a fresh host

- **WHEN** no image is recorded and `update` needs only GitMv Manifest work
- **THEN** ensure builds a base-only image and the Manifest runs in a tools container from it
- **AND** `image.json` records no toolchain floors

### Requirement: Recipe does not opt out of Portage sandboxes

The generated materialize recipe SHALL NOT remove `network-sandbox`, `ipc-sandbox`, `pid-sandbox`, `sandbox`, `usersandbox`, or `userpriv` from `FEATURES`. Portage warnings that a sandbox could not be set up during `docker build` SHALL NOT fail the build.

#### Scenario: FEATURES line has no sandbox opt-out

- **WHEN** ensure renders the recipe
- **THEN** the recipe's `FEATURES` value contains no token beginning with `-` that names a sandbox feature

#### Scenario: Image from an older recipe is rebuilt once

- **WHEN** the recorded image was built from a recipe that disabled the namespace sandboxes
- **THEN** the next ensure treats the generator identity as a mismatch and builds a new image

#### Scenario: Build tolerates denied namespaces

- **WHEN** Docker denies namespace creation during a recipe `RUN` and Portage logs that it is unable to unshare
- **THEN** the emerge continues and the build succeeds

### Requirement: Shared builds occupy one slot after prerequisite file work

An executing shared image build SHALL take one slot. Image waiters take none. Independent GitMv and reuse work may overlap the build when capacity permits. Full-path work SHALL wait for image success at its required floors and the signed commits of required needs-work overlay predecessors. Preserve recipe file prerequisites and delayed provider commits.

#### Scenario: bun-bin overlaps first image build

- **WHEN** untargeted `update` needs work on `dev-lang/bun-bin` and on a full-path Cargo or Go package, and the materialize image is missing
- **THEN** bun-bin rename, Manifest, and egencache complete before a bun-layer `docker build`
- **AND** the full-path package does not start container materialize until ensure succeeds
- **AND** bun-bin’s signed overlay commit MAY be delayed until ensure finishes as specified by `update-apply`

#### Scenario: bun-bin file work precedes bun-layer docker

- **WHEN** untargeted `update` needs work on `dev-lang/bun-bin` and on a full-path Go package, and the materialize image recipe will emerge overlay bun-bin
- **THEN** bun-bin rename, Manifest, and egencache complete before that `docker build`
- **AND** the Go package does not start container materialize until ensure succeeds

#### Scenario: grok-build-bin overlaps first image build

- **WHEN** untargeted `update` needs work on `dev-util/grok-build-bin` and on a full-path Go package, and the materialize image is missing
- **THEN** grok-build-bin phase-1 may overlap the image build when another slot is free
- **AND** the full-path package does not start container materialize until ensure succeeds

#### Scenario: Waiting packages yield the only job

- **WHEN** `--jobs 1` and bun-bin needs work while a full-path package waits on ensure
- **THEN** bun-bin may occupy the job slot for prerequisite file work before the build takes that slot
- **AND** waiting on ensure does not occupy that slot

### Requirement: Full-path node-gyp can prepare before the final image

When the final materialize image and full-path node-gyp preparation depend on each other, update SHALL prepare node-gyp in a compatible existing image or build a separate Node/npm bootstrap image. The final build SHALL wait for the prepared files and available distfiles. Other full-path work SHALL wait for the final image.

#### Scenario: Cold node-gyp update with one slot

- **WHEN** node-gyp needs full materialization and no compatible image is available
- **THEN** the bootstrap build and node-gyp preparation execute in order on the single slot
- **AND** the bootstrap image omits the overlay node-gyp layer and preserves the final image's tag and recorded state
- **AND** the final build sees the new files and can fetch their published distfiles before other full-path work starts

### Requirement: An unexpected error while ensuring is a failed ensure

When an unexpected error is raised while ensuring the materialize image or the node-gyp bootstrap image (for example `docker` cannot be started, or the image record cannot be read), the program SHALL report a failed ensure, with the consequences specified for any failed ensure. The message SHALL start with `failed to ensure materialize image:` and SHALL include the error text. An interrupt or cancellation SHALL NOT be reported as a failed ensure.

#### Scenario: Docker cannot be started

- **WHEN** a full-path unit needs an image and starting `docker` fails with an error instead of a non-zero exit
- **THEN** each full-path unit that waited on the image hard-fails
- **AND** each message starts with `failed to ensure materialize image:` and includes the error text
- **AND** packages that do not need the image continue

#### Scenario: Image record cannot be read

- **WHEN** reading the recorded image information fails with a file error while ensure runs
- **THEN** ensure reports a failed ensure whose message includes that error text
- **AND** the program does not abort with an uncaught file exception

#### Scenario: bun-bin still commits after an unexpected ensure error

- **WHEN** bun-bin rename, Manifest, egencache, and gate succeeded and ensure then raises an unexpected error
- **THEN** the program still creates the bun-bin signed overlay commit
- **AND** the full-path units hard-fail as specified for failed ensure

#### Scenario: Withheld consumer does not retry a raised ensure

- **WHEN** the first ensure of the run raised an unexpected error and bun-bin then commits
- **THEN** a withheld Bun consumer that needs an image hard-fails with that ensure failure
- **AND** the program does not run ensure again for that consumer

#### Scenario: Node-gyp bootstrap raises

- **WHEN** the node-gyp bootstrap image step raises an unexpected error
- **THEN** node-gyp hard-fails with a message that starts with `failed to ensure materialize image:`
- **AND** the update does not abort with an uncaught exception

#### Scenario: An interrupt is not a failed ensure

- **WHEN** the operator interrupts `update` while ensure is running
- **THEN** the update stops as specified for an interrupt
- **AND** no unit is reported as having a failed ensure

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

### Requirement: Image tool ebuilds matter only when an image is needed

`update` SHALL read the overlay ebuilds of the tools that the materialize image installs (`dev-lang/bun-bin`, `dev-lisp/qlot`, `dev-build/node-gyp`) for that image only when a unit of the run needs it, or when the image has to be built again for the Portage tools as specified by `portage-tools-container`. When such an image is needed and one of these ebuilds cannot be read, the command SHALL end with exit status `1` before any overlay change, with an error that names the path.

#### Scenario: No unit needs the image

- **WHEN** a `dev-build/node-gyp` ebuild has no read permission, and the only package that needs work is `dev-lang/deno-bin`, which needs no image, and Docker still has the recorded image
- **THEN** `dev-lang/deno-bin` is committed and pushed
- **AND** `dev-build/node-gyp` fails if it is selected

#### Scenario: A unit needs the image

- **WHEN** a `dev-build/node-gyp` ebuild has no read permission and `dev-util/opencode` needs the image
- **THEN** the command exits with status `1`, names the ebuild, and changes nothing in the overlay
