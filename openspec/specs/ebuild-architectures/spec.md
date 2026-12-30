# ebuild-architectures Specification

## Purpose

Define which architectures an ebuild names in `KEYWORDS`, which USE flags it refuses on an architecture, and how `outdated`, `update` and `rebuild` publish and print a change to them.

## Requirements

### Requirement: Every ebuild gets its architectures from one rule

`outdated`, `update` and `rebuild` SHALL give every version that a package's plan selects the architectures of this capability. The starting set SHALL be the architectures of the version's lanes for a `DepsAndAssets` package, and the policy's list for a `GitMvAndManifest` package. An architecture SHALL stay only when its default dependencies exist. Live ebuilds, account packages, `Unsupported` packages and versions kept only for another package SHALL be left as they are.

#### Scenario: Dependency missing on two architectures

- **WHEN** the lanes of `app-office/gridcraft` 0.20.0 cover nine architectures, and no version of `media-libs/vulkan-loader` names `s390` or `sparc`
- **THEN** its `KEYWORDS` are `-* ~amd64 ~arm ~arm64 ~loong ~ppc64 ~riscv ~x86`

#### Scenario: Dependency appears later

- **WHEN** a later Gentoo tree has a `media-libs/vulkan-loader` and a `sys-apps/xdg-desktop-portal` that name `~s390`
- **THEN** `app-office/gridcraft` gets `~s390` back without a change to the manager

#### Scenario: Prebuilt package without a new version

- **WHEN** `dev-util/kiro-ide-bin` is at upstream's newest version, and a package that it needs by default no longer names `arm64`
- **THEN** `outdated` lists `dev-util/kiro-ide-bin` and `update` publishes it without `~arm64`

#### Scenario: Older version that another package pins

- **WHEN** `dev-lang/bun-bin` 1.4.4 stays only because another ebuild requires exactly that version
- **THEN** its `KEYWORDS` are not changed

### Requirement: Default dependencies of an architecture

An architecture's default dependencies SHALL be the entries of `BDEPEND`, `DEPEND`, `RDEPEND`, `PDEPEND` and `IDEPEND` that apply with the flags that `IUSE` turns on and the architecture's own flags, on Linux with glibc. A dependency exists when a non-live version in Gentoo or the overlay fits its version and slot and names the architecture in `KEYWORDS`, stable or `~`. One alternative of an `||` group is enough. Blockers SHALL be ignored. Versions SHALL compare as in Gentoo, suffixes included.

#### Scenario: Dependency behind a flag that is off

- **WHEN** `media-video/filmcraft` needs `x11-drivers/nvidia-drivers` only with `nvenc`, which is off by default, and no version of it names `riscv`
- **THEN** `~riscv` stays

#### Scenario: Dependency behind a flag that is on

- **WHEN** `dev-util/cargo-update` needs `app-text/ronn-ng` with `man`, which is on by default, and no version of it names `loong`
- **THEN** `~loong` is dropped

#### Scenario: One alternative exists

- **WHEN** an ebuild needs `|| ( dev-util/claude-code-bin dev-util/claude-code )` and only the first names `arm64`
- **THEN** the group exists on `arm64`

#### Scenario: Only a patched version exists

- **WHEN** an ebuild needs `app-arch/unzip` and Gentoo's only version of it is `6.0_p29`
- **THEN** the dependency exists on every architecture that this version names

### Requirement: Dependencies come from the metadata cache

The dependencies, flags and downloads of an ebuild SHALL come from its entry in the overlay's `metadata/md5-cache`, which includes what eclasses add. A version that is not in the overlay yet SHALL use the entry of the ebuild it is made from. When that entry is missing or does not match its ebuild, the package SHALL fail with a message that names the `gencache` command to run, and nothing SHALL be written for it.

#### Scenario: Dependency from an eclass

- **WHEN** an eclass adds a build dependency that the ebuild's own text does not name, and it is missing on `mips`
- **THEN** `~mips` is dropped

#### Scenario: Stale entry

- **WHEN** the ebuild of `dev-util/biodiff` was edited after its cache entry was written
- **THEN** `outdated` and `update` report the package as failed and name `gencache --force dev-util/biodiff`
- **AND** the other packages continue

### Requirement: A flag that cannot work on an architecture is refused

For each flag in `IUSE`, the rule SHALL look at every architecture that stays once more, with only that flag changed from its default. When a dependency is then missing, the ebuild SHALL add `arch? ( !flag )` to `REQUIRED_USE`, or `arch? ( flag )` for a flag that is on by default. These rules SHALL stand in one marked block that the manager owns. A rule that no longer applies SHALL be removed, and any other part of `REQUIRED_USE` SHALL stay unchanged.

#### Scenario: Optional driver without a package

- **WHEN** `nvenc` in `media-video/filmcraft` needs a package that is missing on `arm`, `loong`, `ppc64` and `riscv`
- **THEN** `REQUIRED_USE` refuses `nvenc` on these four architectures
- **AND** `REQUIRED_USE` still has `|| ( gui cli )` and `gui? ( || ( X wayland ) )`

#### Scenario: Driver becomes available

- **WHEN** a later Gentoo tree has the package on `riscv`
- **THEN** the next revision or version has no rule for `riscv`

#### Scenario: Rule written by hand

- **WHEN** an ebuild refuses a flag on `arm64` outside the marked block, for a reason that no dependency shows
- **THEN** that rule stays

### Requirement: Listed architectures of renamed packages

The policy of every `GitMvAndManifest` package SHALL list its architectures: `amd64` for `net-analyzer/witen-warden-bin`; `amd64`, `ppc`, `ppc64`, `riscv`, `sparc`, `x86` and `x64-macos` for `dev-lisp/qlot`; `amd64` and `arm64` for each other one. A `-*` token SHALL stay when the ebuild has one and SHALL NOT be added. When an ebuild names no download for a listed architecture, the package SHALL fail with a message that names it, and nothing SHALL be written.

#### Scenario: List and ebuild differ

- **WHEN** the `KEYWORDS` of `dev-lang/deno-bin` are `-* ~amd64`, and its `SRC_URI` has a file for `arm64`
- **THEN** the next revision or version has `-* ~amd64 ~arm64`

#### Scenario: No download for a listed architecture

- **WHEN** the `SRC_URI` of `dev-lang/deno-bin` names a file only for `amd64`
- **THEN** the package fails and the message names `arm64`

#### Scenario: One download for all

- **WHEN** the `SRC_URI` of `dev-lisp/qlot` names one file without an architecture condition
- **THEN** every listed architecture has a download

### Requirement: An architecture change is a new revision

When the architectures or flag rules of a version in the overlay change and the version does not, `update` SHALL publish the change as that version's next revision, under the rules for every other revision. When the package also gets a new version, that version SHALL carry the change, and the old one SHALL NOT get a revision for it.

#### Scenario: Only architectures change

- **WHEN** `app-office/gridcraft` 0.20.0 is the planned version and loses `s390` and `sparc`
- **THEN** `update` smoke tests, commits and pushes `gridcraft-0.20.0-r1.ebuild`, and `gridcraft-0.20.0.ebuild` is gone

#### Scenario: New version at the same time

- **WHEN** 0.21.0 replaces 0.20.0 in the same run
- **THEN** `gridcraft-0.21.0.ebuild` has the reduced `KEYWORDS`
- **AND** no `gridcraft-0.20.0-r1.ebuild` is published

### Requirement: No architecture left is an error

When an architecture stays for none of a package's planned versions, the package SHALL fail with a message that names the missing dependencies. Its ebuilds SHALL stay unchanged, and other packages SHALL continue.

#### Scenario: Dependency removed from Gentoo

- **WHEN** Gentoo no longer has `dev-python/pdm`, which `dev-util/cmake-language-server` always needs
- **THEN** `outdated` and `update` report the package as failed and name `dev-python/pdm`
- **AND** the overlay keeps the package's ebuilds

### Requirement: Architectures are worked out in every run

The architectures and flag rules SHALL be worked out in every run from its managed Gentoo tree and the overlay, also when the versions come from the check cache. A dependency on another overlay package SHALL count with the architectures that this package's ebuilds have at that point. When they change in the same run, the packages that need it SHALL follow in the next run.

#### Scenario: Versions from the check cache

- **WHEN** `dev-util/codex` gains `~arm64` between two runs, and the plan of `dev-util/codex-as-mcp` is still in the check cache
- **THEN** the second run lists `dev-util/codex-as-mcp` with `adds arm64`

### Requirement: An architecture change prints one line

For a version whose only change is its architectures or flag rules, `outdated` SHALL print the single line `category/package FROM -> TO (CHANGES)`, where `TO` is the new revision. `update` SHALL print the same line after the push. No lane line SHALL be printed for that version. When the version or other content changes too, the usual lines SHALL be printed instead.

#### Scenario: One line for all lanes

- **WHEN** six rust lanes target `app-office/gridcraft` 0.20.0, and only its architectures change
- **THEN** `outdated` prints exactly `app-office/gridcraft 0.20.0 -> 0.20.0-r1 (drops s390, sparc: no media-libs/vulkan-loader, sys-apps/xdg-desktop-portal)` for it

#### Scenario: New version

- **WHEN** 0.21.0 replaces 0.20.0 and has fewer architectures
- **THEN** the usual `0.20.0 -> 0.21.0` lines are printed, without the architecture change

### Requirement: The line names each change and its reason

`CHANGES` SHALL be joined with `; `, in this order: `drops ARCHES: no PACKAGES` for each set of missing packages; `drops ARCHES` for an architecture that left the starting set; `adds ARCHES`; `refuses FLAG on ARCHES` and `requires FLAG on ARCHES` for each new flag rule; `frees FLAG on ARCHES` for each removed one. Architectures and packages SHALL be sorted and joined with `, `. For an `||` group, every alternative SHALL be named.

#### Scenario: Two reasons

- **WHEN** `app-text/pdfcraft` 0.23.2 lacks `dev-lang/nasm` on `arm`, and lacks `dev-lang/nasm` and `media-libs/vulkan-loader` on `s390` and `sparc`
- **THEN** the line ends with `(drops arm: no dev-lang/nasm; drops s390, sparc: no dev-lang/nasm, media-libs/vulkan-loader)`

#### Scenario: Added architecture

- **WHEN** only `arm64` is added to `dev-util/claude-agent-acp` 0.120.1
- **THEN** the line ends with `(adds arm64)`

#### Scenario: Flag rule

- **WHEN** the only change to an ebuild is a rule that refuses `nvenc` on `arm` and `riscv`
- **THEN** the line ends with `(refuses nvenc on arm, riscv)`
