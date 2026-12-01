# Spec Delta

## MODIFIED Requirements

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
