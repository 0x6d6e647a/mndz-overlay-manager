# dev-util-autolith-seed Specification

## Purpose

Requirements for the manually seeded `dev-util/autolith` overlay package (v0.17.2), including offline deps assets (`.qlot/` + vendored fff), SBCL floor and identity stamping, LICENSE inventory (Autolith, installed `.qlot`, fff-c crate SPDX, overlay COLL-Attribution), two-dest private layout (`/usr/share/autolith`, `/usr/$(get_libdir)/autolith`, and `/usr/bin/autolith` wrapper), relocatable dumped cores (Lisp sources resolve from the share dest; Quicklisp local-projects index under XDG cache), a pruned installed share set (Autolith Lisp, runtime `.qlot/`, packed fabricated `.git`, wrapper launchers, recovery/image scripts — not a full source checkout), USE/test/KEYWORDS, and operator smoke acceptance. This is overlay/seed product truth, not mndz-overlay-manager runtime behavior.

## Requirements

### Requirement: Package identity and version pin

The seeded package SHALL be `dev-util/autolith` at Portage version `0.17.2`, corresponding to upstream GitHub tag `v0.17.2` on `luciusmagn/autolith`. The seed SHALL NOT use a newer upstream tag for the initial ebuild. The live ebuild filename SHALL be `autolith-0.17.2.ebuild` without a `-r0` suffix; content-only fixes before or after first publish SHALL use `-r1` or greater when a revision bump is required.

#### Scenario: Filename and tag

- **WHEN** the seed package is added to the overlay
- **THEN** the ebuild path is `dev-util/autolith/autolith-0.17.2.ebuild` (or `autolith-0.17.2-rN.ebuild` only if a content revision is required)
- **AND** the primary source archive is the GitHub archive for tag `v0.17.2`

### Requirement: Metadata description and license

The ebuild SHALL set `DESCRIPTION` to a short summary synthesizing upstream README and GitHub (live self-modifying Common Lisp AI agent), `HOMEPAGE` to `https://github.com/luciusmagn/autolith`, and a `LICENSE` field that lists Gentoo `licenses/` tokens covering Autolith itself (ISC) **and** every installed `.qlot` software project, colorlisp vendor trees shipped with those sources, fff itself (MIT), and unique SPDX tokens from crates linked into `libfff_c.so`. The field SHALL NOT be solely `ISC`. Token names SHALL match files under Gentoo `licenses/` or overlay `licenses/`. When a shipped project uses COLL-Attribution, the overlay SHALL provide `licenses/COLL-Attribution` and the ebuild SHALL include that token. An ebuild comment SHALL name each inventoried `.qlot` project (and Autolith / fff) mapped to its token; fff-c crate licenses MAY be summarized as unique SPDX tokens rather than one line per crate. `metadata.xml` SHALL declare GitHub remote-id `luciusmagn/autolith`.

#### Scenario: License and homepage

- **WHEN** the ebuild is inspected
- **THEN** the homepage is `https://github.com/luciusmagn/autolith`
- **AND** `LICENSE` includes `ISC`
- **AND** `LICENSE` includes at least one additional Gentoo or overlay license token required by an installed `.qlot` project or fff-c crate that is not ISC

#### Scenario: COLL-Attribution overlay token

- **WHEN** the ebuild `LICENSE` includes `COLL-Attribution`
- **THEN** overlay `licenses/COLL-Attribution` exists

#### Scenario: fff-c crate tokens are present

- **WHEN** the ebuild `LICENSE` is inspected after the inventory
- **THEN** it includes `Apache-2.0` and `MPL-2.0` in addition to `ISC` and `MIT`

### Requirement: Offline deps assets publish

A dependency tarball named `autolith-0.17.2-deps.tar.xz` SHALL be published to mndz-overlay-assets as release tag `autolith-0.17.2` with checksum sidecars under `dev-util/autolith/`. The tarball SHALL contain a top-level `.qlot/` tree produced from the tag’s `qlfile.lock` and a top-level `fff/` tree for the commit pinned in upstream `native/fff/commit`, including Cargo vendor output sufficient for offline `cargo build --offline`. The ebuild SHALL reference the release via a fully parameterized assets `SRC_URI` using `${PV}`.

#### Scenario: Assets URL form

- **WHEN** the ebuild is written
- **THEN** it contains a `SRC_URI` entry of the form  
  `https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/autolith-${PV}/autolith-${PV}-deps.tar.xz`

#### Scenario: Offline fff build inputs

- **WHEN** the deps tarball is unpacked for compile
- **THEN** fff can be built with cargo offline using vendored crates (no crates.io access)

### Requirement: Deps tarball helper script

The mndz-overlay repository SHALL include `autolith-make-deps-tarball.py` at the overlay root (alongside other `*-make-*-tarball.py` helpers) that builds the deps tarball layout for a given Autolith checkout/tag. The script is for developer/seed materialize hosts with network; Portage SHALL NOT invoke it during emerge.

#### Scenario: Helper present

- **WHEN** the seed change is complete in the overlay
- **THEN** `autolith-make-deps-tarball.py` exists at the overlay root and documents usage consistent with other overlay helpers

### Requirement: SBCL floor dependency and identity stamp

The ebuild SHALL depend on `>=dev-lisp/sbcl-2.6.4:=[source]` (build and run). At compile time it SHALL refuse a host SBCL older than the floor from upstream `sbcl.version` at the packaged tag, and SHALL stamp the installed package so Autolith’s expected SBCL version equals the build-time `lisp-implementation-version`. The package SHALL provide a matching SBCL source root for that same version (synthetic root over Gentoo `USE=source` paths, or full source unpack fallback) and export it to the runtime via `AUTOLITH_SBCL_SOURCE_ROOT` (and system SBCL via `AUTOLITH_SBCL`).

#### Scenario: Floor and stamp

- **WHEN** the package is built against Gentoo SBCL 2.6.6 with `USE=source`
- **THEN** the installed Autolith tree expects SBCL 2.6.6 (not the unstamped upstream 2.6.4 pin alone)
- **AND** the runtime can resolve matching SBCL sources for that version

### Requirement: No network SBCL install at runtime

The packaged install SHALL NOT download SBCL binaries or sources from the network during normal `autolith` invocation. Network-oriented installers (`bin/autolith-runtime` download paths, release `script/install`) SHALL be disabled, omitted as entrypoints, or hard-failed with a message directing operators to system SBCL.

#### Scenario: No curl install path

- **WHEN** a user runs the installed `autolith` without a pre-managed Autolith SBCL under XDG
- **THEN** the process uses system SBCL from the dependency and does not attempt to fetch SBCL from SourceForge or similar

### Requirement: Private application layout and wrapper

The package SHALL install Autolith as a private application, with architecture-independent files under `/usr/share/autolith` and architecture-specific files under `/usr/$(get_libdir)/autolith`. The package SHALL NOT inherit `common-lisp-3` as the primary layout.

#### Scenario: Runtime payload and provenance

- **WHEN** Portage builds and installs the package
- **THEN** share contains `src/`, `autolith.asd`, `qlfile`, `qlfile.lock`, `sbcl.version`, `VERSION`, and the runtime `.qlot/` tree with the Quicklisp client, dist software, and ColorLisp `languages/` queries
- **AND** share contains `bin/autolith`, `bin/autolith-active`, `bin/autolith-runtime`, `bin/autolith-search-worker`, recovery sources and image builders hashed into the cores, and synthetic `sbcl-source`
- **AND** share contains `sbcl-source-releases.sha256` when the packaged tag has that file
- **AND** libdir contains ELF shared objects, the `libexec` helper, and both cores and manifests
- **AND** Portage fabricates Git provenance from the selected install payload before building either core, then packs the repository with `git gc --prune=now`, a stat-less index via `read-tree HEAD`, and no sample hooks

#### Scenario: Wrapper entrypoint

- **WHEN** the package is emerged
- **THEN** `/usr/bin/autolith` exists and runs the packaged Autolith for `autolith --version`
- **AND** the wrapper sets SBCL, SBCL source root under share, native library and core paths under libdir, and wrapper-scoped Git `safe.directory` entries for share and its `.git`

#### Scenario: Two dests after emerge

- **WHEN** the package is emerged
- **THEN** `/usr/share/autolith/bin/autolith` exists
- **AND** `/usr/$(get_libdir)/autolith/lib/libfff_c.so` exists
- **AND** `/usr/share/common-lisp/systems/autolith.asd` is not installed by this package

#### Scenario: Fabricated git matches installed tracked files

- **WHEN** the package is emerged
- **THEN** `/usr/share/autolith/.git` exists
- **AND** `git -C /usr/share/autolith status --porcelain` (with `safe.directory` equal to that tree) is empty with `--untracked-files=all`
- **AND** packaged `HEAD` matches the selected tracked installed payload
- **AND** a non-root user in the wrapper environment can clone the packaged commit using `git clone --no-checkout --no-hardlinks /usr/share/autolith/ <destination>`

### Requirement: Installed share omits packaging and compile-only trees

The share SHALL contain every file of the release except the packaging and compile-only files that the ebuild names for removal. It SHALL contain upstream `docs/` and `lodes/` exactly as the release ships them. `script/bootstrap` SHALL be a tracked Gentoo stub. The release's `tests/` tree SHALL NOT be installed, whatever the `test` USE flag, and `src_test` SHALL remain an offline load/version check.

#### Scenario: Runtime docs and build-only files

- **WHEN** Portage stages the package
- **THEN** share includes the release's whole `docs/` tree, including prompt templates, agent reference files, release notes and screenshots
- **AND** it omits `flake.lock`, `nix/`, `bin/autolith-release`, `script/install`, `script/qlot-install.lisp`, `script/build-fff`, `script/build-fff.lisp`, `sbcl-source.sha256`, `native/fff/`, `AGENTS.md`, `AUTOLITH.org`, `Formula/`, `justfile`, and `release/`

#### Scenario: New upstream doc is installed

- **WHEN** a release adds a file under `docs/` that the runtime reads, such as `docs/annealing-prompt.org`
- **THEN** share includes that file without an ebuild change

#### Scenario: New upstream directory is installed

- **WHEN** a release adds a top-level directory that the ebuild does not name for removal
- **THEN** share includes that directory without an ebuild change
- **AND** its files are part of the packaged Git commit, so the image does not record dirty source

#### Scenario: Lode test files are installed

- **WHEN** a release ships test files under `lodes/`, which upstream hashes as image inputs
- **THEN** share includes them

#### Scenario: Packaging trees are absent after emerge

- **WHEN** the package is emerged
- **THEN** `/usr/share/autolith/tests` does not exist
- **AND** `/usr/share/autolith/server` does not exist
- **AND** `/usr/share/autolith/flake.nix` does not exist
- **AND** `/usr/share/autolith/.github` does not exist

#### Scenario: Gentoo bootstrap guidance

- **WHEN** the packaged `script/bootstrap` is invoked
- **THEN** it exits nonzero and directs the operator to re-emerge `dev-util/autolith` without contacting the network

### Requirement: ColorLisp vendor C is compile-only

`src_compile` SHALL build `libcolorlisp-tree-sitter.so` from the deps tarball ColorLisp vendor C. After that library exists, `src_install` SHALL NOT install ColorLisp `vendor/grammars/`, `vendor/tree-sitter/`, `vendor/common/`, or `native/colorlisp-tree-sitter.c`. Share SHALL keep ColorLisp Lisp sources, `.asd`, and `languages/` query files. The deps tarball SHALL still contain the vendor C for compile. Installed `.qlot` MAY omit tmp leftovers, `cl-exec-sandbox` `build/` helper copies, bordeaux-threads `docs/`, ironclad `testing/`, cffi `doc/`/`tests`/`examples`, and nested `.github/` under dist software. Installed `.qlot` SHALL keep local-time `zoneinfo/` and ironclad `doc/` when that directory is an `ironclad/core` ASDF component.

#### Scenario: Highlight queries remain, parser C does not

- **WHEN** the package is emerged
- **THEN** `/usr/$(get_libdir)/autolith/lib/libcolorlisp-tree-sitter.so` exists
- **AND** ColorLisp `languages/` exists under `/usr/share/autolith/.qlot`
- **AND** ColorLisp `vendor/grammars` does not exist under `/usr/share/autolith/.qlot`

### Requirement: Offline native and Lisp compile

`src_compile` (and related phases) SHALL build without network access for Autolith dependencies: load from the deps tarball `.qlot/` tree, build fff with cargo offline from vendored crates, build other private natives as required, and produce recovery and active cores when using emerge-time core packaging (preferred C lean A; pure system-core layout allowed if hybrid is not workable).

#### Scenario: FEATURES network isolation for package deps

- **WHEN** Autolith is compiled with Portage network isolation for the package build
- **THEN** compile does not require fetching qlot or cargo crates from the internet

### Requirement: KEYWORDS and bubblewrap

`KEYWORDS` SHALL follow `ebuild-architectures`, in tilde form and without a `-*` token. The ebuild SHALL runtime-depend on `sys-apps/bubblewrap` without a condition, so an architecture without that package SHALL NOT be listed.

#### Scenario: Keyword set

- **WHEN** the sbcl lanes cover `amd64`, `ppc`, `ppc64`, `riscv`, `sparc`, `x86` and `x64-macos`, and `sys-apps/bubblewrap` names neither `sparc` nor `x64-macos`
- **THEN** `KEYWORDS` is `~amd64 ~ppc ~ppc64 ~riscv ~x86`
- **AND** bubblewrap is in `RDEPEND`

### Requirement: test USE gate

The ebuild SHALL include `test` in `IUSE` and set `RESTRICT` to include `!test? ( test )`. `src_test` SHALL run a minimal offline verification against the source tree when Portage allows the test phase. Staged install validation SHALL run regardless of the test USE flag. The ebuild SHALL NOT inherit `shell-completion` or declare bash/zsh/fish completion USE flags solely for Autolith (upstream provides no shell completion generator).

#### Scenario: tests restricted when USE=-test

- **WHEN** `USE=-test` and the package is emerged with `FEATURES=test`
- **THEN** the test phase is restricted and does not run package tests

#### Scenario: no shell-completion USE

- **WHEN** the ebuild is inspected
- **THEN** it does not declare `bash-completion`, `zsh-completion`, or `fish-completion` USE flags for Autolith shell integration

### Requirement: Dumped cores relocate Lisp paths to the live share dest

After emerge, recovery and active cores SHALL NOT resolve Autolith or vendored `.qlot` Lisp sources, the private fff helper script, or ASDF compile outputs via Portage `${S}` or `${T}`. Image entry SHALL translate dump-time source-root pathnames to the launcher source-root argument (the share dest). The dumped Lisp SHALL NOT hardcode `/usr/share/autolith`. Debug source namestrings recorded for files compiled from `${S}` SHALL name the corresponding paths under the live share dest. Architecture-specific dests (ELF, `libexec`, cores) SHALL remain under `/usr/$(get_libdir)/autolith`.

#### Scenario: Session start does not use the Portage workdir

- **WHEN** the package is emerged and `FEATURES` does not include `noclean`
- **AND** a user starts Autolith from `PATH` without `--version` or `--help`
- **THEN** the process does not report the private fff helper missing at a path under `/var/tmp/portage`
- **AND** `bin/autolith-search-worker` is resolved under `/usr/share/autolith`

#### Scenario: Lisp dest stays share

- **WHEN** the package is emerged
- **THEN** session-start Lisp source resolution for Autolith uses `/usr/share/autolith`
- **AND** it does not use `/usr/$(get_libdir)/autolith` as the Autolith source-root

### Requirement: Quicklisp local-projects index is user cache

The packaged share `.qlot` tree SHALL remain read-only for an unprivileged user. Quicklisp’s local-projects system index SHALL be written under the user’s XDG cache directory, not under `/usr/share/autolith/.qlot/local-projects`. Dumped cores and `--from-source` SHALL both use that cache directory for the index. Share SHALL NOT be made writable to satisfy Quicklisp.

#### Scenario: Share index is not rewritten

- **WHEN** a user starts packaged Autolith or `autolith --from-source` without write access to `/usr/share/autolith`
- **THEN** the process does not fail because `/usr/share/autolith/.qlot/local-projects/system-index.txt` is not writable

### Requirement: Operator smoke acceptance covers failure and explicit recovery

The operator SHALL verify the published candidate under an unprivileged account, with successful candidate version output, healthy active and recovery probes, a clone of packaged provenance, and positive session-start evidence for the relocated helper and default tool registry. Acceptance SHALL include a forced active failure that surfaces its status with pristine-session advice, and an explicit recovery that boots pristine committed source.

#### Scenario: smoke commands

- **WHEN** the candidate is emerged
- **THEN** `autolith --version` exits successfully and reports the installed PV
- **AND** both packaged core probes report valid records
- **AND** an offline exercise builds the default tool registry and resolves the packaged search worker under the share directory

#### Scenario: Active failure does not recover automatically

- **WHEN** an unprivileged user forces the installed active path to fail with fresh user state
- **THEN** the launcher exits with the injected status and prints the advice to run `autolith --pristine`
- **AND** no recovery checkout is created

#### Scenario: Explicit pristine recovery

- **WHEN** an unprivileged user requests recovery with fresh user state
- **THEN** recovery clones the packaged commit and boots pristine committed source
- **AND** exactly one recovery checkout exists, at the packaged commit, with a clean working tree
- **AND** a version request reports the installed PV and exits successfully

### Requirement: Staged runtime input validation

The package SHALL reject the staged image when any of these hold:
- a built active-core manifest input is missing from the share tree
- a file that the packaged Autolith system definition declares is absent
- the staged active core fails its own probe against the staged tree
- a core manifest is unreadable or does not match packaged provenance

A newer manifest format version alone SHALL NOT be grounds for rejection.

#### Scenario: Staged manifest input is missing

- **WHEN** `src_install` stages an image without a path recorded in the active manifest
- **THEN** installation fails with a diagnostic naming the missing path

#### Scenario: Runtime data is missing outside the manifest

- **WHEN** the staged image omits the packaged release's onboarding resource
- **THEN** installation fails even if all active manifest paths are present

#### Scenario: Declared static file is missing

- **WHEN** the staged share lacks a static file that the packaged `autolith.asd` declares, such as `docs/annealing-prompt.org`
- **THEN** installation fails with a diagnostic naming that path

#### Scenario: Active core does not match the staged tree

- **WHEN** the staged active core's own probe rejects the staged tree, for example because its record names the Portage build directory as its source root
- **THEN** installation fails

#### Scenario: Newer manifest format

- **WHEN** a release writes its active image manifest in a newer format version
- **AND** the staged active core passes its own probe and the provenance checks
- **THEN** validation does not fail because of that version

#### Scenario: Recovery provenance differs

- **WHEN** the staged recovery manifest records a commit different from the packaged repository's HEAD
- **THEN** installation fails with a provenance diagnostic

#### Scenario: Every retained version

- **WHEN** retained versions build images in different manifest formats
- **THEN** the shared validator accepts each correct staged image

### Requirement: Build-time SBCL paths follow the build root

While building, the ebuild SHALL take the Gentoo `USE=source` SBCL sources behind the synthetic source root, and any `SBCL_HOME` default it sets, from the build root (`BROOT`) of the SBCL that runs the build, not from a literal `/usr`. An `SBCL_HOME` already set in the build environment SHALL be kept.

#### Scenario: Gentoo Prefix build

- **WHEN** the package is built in a prefix at `/home/prefix/gentoo` against SBCL with `USE=source`
- **THEN** the build finds the SBCL sources under `/home/prefix/gentoo/usr/lib64/sbcl/src` (or the libdir in use)
- **AND** it does not fail with `Gentoo SBCL sources missing at /usr/lib64/sbcl/src`

#### Scenario: Native build

- **WHEN** the package is built with an empty `BROOT`
- **THEN** the build uses `/usr/$(get_libdir)/sbcl/src`

#### Scenario: Every retained version

- **WHEN** more than one autolith version stays in the overlay
- **THEN** each retained version satisfies this requirement

### Requirement: Active image records the live share root

When the image format records the source root an image was built from, the installed active core SHALL record the live share dest (`${EPREFIX}/usr/share/autolith`), not Portage `${S}`. Its own probe SHALL therefore pass against the installed share. Image checks during the build SHALL still pass against `${S}`. Images whose format records no source root SHALL be unchanged.

#### Scenario: Native install passes its own probe

- **WHEN** a version whose image records its source root is emerged natively
- **AND** the installed active core is probed with `/usr/share/autolith/` as its source root
- **THEN** the probe reports a valid record whose source root is `/usr/share/autolith/`
- **AND** the probe does not report that the image does not match the source

#### Scenario: Prefix install passes its own probe

- **WHEN** such a version is emerged in a prefix at `/home/prefix/gentoo`
- **THEN** the installed active core records `/home/prefix/gentoo/usr/share/autolith/` and passes its probe against that directory

#### Scenario: Interactive start uses the packaged image

- **WHEN** an unprivileged user starts the installed Autolith on a terminal with fresh user state
- **THEN** the launcher runs the packaged active core
- **AND** it does not report that the fast startup image is missing or stale

#### Scenario: Format without a recorded root

- **WHEN** a retained version's image format records no source root
- **THEN** its active image record is left exactly as the image format writes it
- **AND** its probe still passes against the installed share

### Requirement: Packaged repository clone check follows the installing owner

Acceptance SHALL expect the packaged `.git` to be owned by the owner of the installed prefix root: root for a native install, the prefix owner in Gentoo Prefix. A non-root clone of the packaged commit SHALL succeed in both.

#### Scenario: Native ownership

- **WHEN** the clone check runs against a native install
- **THEN** it expects the packaged `.git` to be owned by uid 0, and the clone obtains the packaged commit

#### Scenario: Prefix ownership

- **WHEN** the clone check runs against an install in a prefix whose root `/home/prefix/gentoo` is owned by the prefix owner
- **THEN** it expects the packaged `.git` to be owned by that owner, not uid 0
- **AND** the clone obtains the packaged commit

### Requirement: Image builds leave the source tree clean

The package SHALL fail to build when, after both cores are built, the source tree they were built from differs from the committed payload. The failure SHALL name each changed or untracked file. The dependency tree under `.qlot/` is not part of the payload and SHALL NOT count.

#### Scenario: Builder writes a file into the source tree

- **WHEN** an image build leaves an untracked file or changes a committed file in the source tree
- **THEN** the build fails before the install phase with a message that names the file

#### Scenario: Builder leaves the tree alone

- **WHEN** both cores build and the source tree still matches the committed payload
- **THEN** the build continues to the install phase

### Requirement: Installed package activates lodes

From 0.79.0, the installed active core SHALL activate every lode packaged under the share's `lodes/`, and a user-written lode that depends on Autolith. It SHALL do so without reloading or recompiling systems already in the image, and without reading the Portage build directory.

#### Scenario: Packaged lode

- **WHEN** an unprivileged user declares `autolith-lsp` with the installed share as its `:file` source and activates it
- **THEN** the lode becomes active

#### Scenario: User-written lode

- **WHEN** an unprivileged user declares a lode of their own whose system depends on `autolith`, and activates it
- **THEN** the lode becomes active

#### Scenario: Build directory is gone

- **WHEN** Portage has deleted the package's build directory
- **THEN** packaged and user-written lodes still activate

#### Scenario: Gentoo Prefix install

- **WHEN** the package is installed in a prefix at `/home/prefix/gentoo` and a lode is declared with `/home/prefix/gentoo/usr/share/autolith/` as its source
- **THEN** the lode becomes active

### Requirement: Upgrade message explains packaged lodes

When a version that ships `lodes/` replaces a version below 0.79.0, the package SHALL print a post-install message. The message SHALL say that the language server, debugger, structural editing and Emacs tools must now be declared, and SHALL give a declaration with the installed share path. It SHALL suggest the optional Emacs packages that are not installed, and name `ast-grep` as the structural lode's requirement.

#### Scenario: Upgrade from a version with built-in tools

- **WHEN** 0.79.0 replaces 0.78.0
- **THEN** the message shows a `declare-lode` form with `/usr/share/autolith/` under the install's `EPREFIX`

#### Scenario: Upgrade between versions with lodes

- **WHEN** a later version replaces 0.79.0
- **THEN** the message is not printed

#### Scenario: Version without lodes

- **WHEN** the installed version ships no `lodes/` directory
- **THEN** the message is not printed

#### Scenario: No USE flags for lodes

- **WHEN** the ebuild is inspected
- **THEN** it declares no USE flag that selects a lode

### Requirement: Post-install probe checks the active core

When the package is installed into the running system, it SHALL probe the installed active core against the installed share. A failed probe SHALL print a warning that says to re-emerge the package, and SHALL NOT fail the install. An install into another root SHALL NOT run the probe.

#### Scenario: Healthy install

- **WHEN** the package is installed from source or from a binary package, and the active core matches the share
- **THEN** the probe runs and prints no warning

#### Scenario: Broken active core

- **WHEN** the installed active core cannot start or does not match the share
- **THEN** the install finishes with a warning that says to re-emerge `dev-util/autolith`

#### Scenario: Install into another root

- **WHEN** the package is installed with `ROOT` set to another directory
- **THEN** the probe does not run

### Requirement: Messages name no fixed SBCL version

A message that the ebuild prints or installs SHALL name `dev-lisp/sbcl` without a version, or with a version that is computed while the package is built or run. It SHALL NOT contain an SBCL version that is written into the ebuild. An atom in a message SHALL be a valid Portage atom.

#### Scenario: Host SBCL is too old

- **WHEN** the package is configured with an SBCL older than the floor of the packaged tag
- **THEN** the build stops with a message that names the host version and `>=dev-lisp/sbcl-<floor>[source]`, with the floor read from the packaged tag

#### Scenario: SBCL is missing at run time

- **WHEN** the installed `bin/autolith-runtime` finds no SBCL
- **THEN** it exits nonzero and says to set `AUTOLITH_SBCL` or to install `dev-lisp/sbcl`, without a version

#### Scenario: Dependency is raised

- **WHEN** `update` writes a version with a higher SBCL floor from an existing ebuild
- **THEN** no message of the new ebuild names the old floor

#### Scenario: Every retained version

- **WHEN** more than one autolith version stays in the overlay
- **THEN** each retained version satisfies this requirement

### Requirement: Advice for a different SBCL version

When the SBCL that the installed `bin/autolith-runtime` uses differs from the version that the package was built with, the adapter SHALL exit nonzero and name both versions. It SHALL say to re-emerge `dev-util/autolith`, or to unset `AUTOLITH_SBCL` when that variable names another SBCL. It SHALL NOT say to install SBCL.

#### Scenario: SBCL was upgraded after the build

- **WHEN** the package was built with SBCL 2.6.10 and the adapter finds SBCL 2.6.11
- **THEN** the message names both versions and says to re-emerge `dev-util/autolith`
- **AND** it does not say to install `dev-lisp/sbcl`

### Requirement: Optional recovery inputs follow the packaged release

A recovery input that only some releases record SHALL be required, in the staged recovery manifest and in the share tree, exactly when the packaged release's own recovery builder lists it. A file that the builder does not list SHALL NOT be a reason to reject the image, even when the share tree contains it.

#### Scenario: Release records the minimum version file

- **WHEN** the recovery builder lists `sbcl-minimum.version` and the staged recovery manifest has no entry for it
- **THEN** installation fails with a diagnostic that names the missing entry

#### Scenario: Release ships the file without recording it

- **WHEN** the share tree contains `sbcl-minimum.version`, the recovery builder does not list it, and the staged recovery manifest has no entry for it
- **THEN** validation does not fail because of that file
