## Purpose

Bun deps packaging from GitHub tag (BunCache or InstallTree), Bun requirement probing (`engines.bun` or `packageManager` fallback, minimum vs compile-pin exact), bun-bin slot/install contract and BDEPEND atoms, overlay bun-bin ceilings, image Bun gate, and enablement of `dev-util/ralph-tui` and `dev-util/opencode` under `DepsAndAssets Bun`.

## Requirements

### Requirement: Bun cache tarball from GitHub tag

For `DepsAndAssets Bun` full-path materialization of PV for packages that use **BunCache** packaging (including `dev-util/ralph-tui`), the program SHALL: (1) clone the package’s GitHub source into the unit `work/` directory under the product temporary workspace defined by `temp-workspace` and check out the tag formed by the source tag prefix plus that PV; (2) require a `bun.lock` at the repository root and hard-fail if missing; (3) run `bun install --frozen-lockfile --cache-dir <bun-cache-path>` with the cache directory under the unit workspace so the cache can be packaged; (4) rewrite any absolute symbolic links under `bun-cache/` to relative targets that exist in that tree, as specified by `hermetic-asset-materialize`, and hard-fail if any absolute link remains; (5) create `{pn}-{pv}-deps.tar.xz` under the unit `out/` whose top-level entry is `bun-cache/`, packing with the hermetic tar/xz rules specified by `hermetic-asset-materialize`; (6) after writing the final deps tarball path, verify that the file is an xz-compressed stream and hard-fail if it is plain tar or otherwise not xz. Full-path clone, `bun install`, rewrite, and pack SHALL run in the materialize container. The program SHALL implement this in Haskell orchestration and SHALL NOT invoke overlay Python helper scripts. Unit temporary trees SHALL follow the `temp-workspace` lifecycle (delete on success or soft-skip; retain on hard-fail with path in the error).

#### Scenario: Tarball layout for ralph-tui

- **WHEN** bun cache construction succeeds for PN `ralph-tui` at PV `0.12.0`
- **THEN** the output file is named `ralph-tui-0.12.0-deps.tar.xz` and unpacking yields a top-level `bun-cache` directory

#### Scenario: Missing lockfile hard-fails

- **WHEN** the checked-out tag has no `bun.lock` at the repository root
- **THEN** materialization hard-fails before assets publish

#### Scenario: Bun deps pack uses extreme multi-thread xz

- **WHEN** the manager packs a BunCache deps tarball
- **THEN** the pack process uses `XZ_OPT` containing `-T` equal to the resolved `--xz-threads` value and `-9e` (hermetic-asset-materialize)

#### Scenario: Bun deps pack rejects non-xz body

- **WHEN** the final `{pn}-{pv}-deps.tar.xz` path is not an xz-compressed stream after pack
- **THEN** materialize hard-fails before assets publish treats the file as successful

#### Scenario: BunCache alias links are relative

- **WHEN** bun cache construction packs the deps tarball
- **THEN** every symlink member under `bun-cache/` has a relative target present in the archive

### Requirement: Bun source and technique pairing

Apply for `DepsAndAssets Bun` SHALL require `UpdateSource` to be `GitHub`. If the technique is `DepsAndAssets Bun` but the source is not `GitHub`, apply SHALL hard-fail without publishing assets.

#### Scenario: Wrong source type

- **WHEN** technique is `DepsAndAssets Bun` and source is `Npm`
- **THEN** apply hard-fails before materialization

### Requirement: Overlay bun-bin slot and install contract

Overlay `dev-lang/bun-bin` SHALL use one ebuild template for all non-live PVs. The **newest** non-live PV SHALL have `SLOT="0"` and SHALL install `/usr/bin/bun-${PV}` plus unversioned `/usr/bin/bun` and `/usr/bin/bunx` symlinks to that binary, and SHALL install shell completions under the unversioned name `bun` when those IUSE flags are enabled. Every **kept compile-pin** PV that is not the newest SHALL have `SLOT="${PV}"` and SHALL install **only** `/usr/bin/bun-${PV}` (no unversioned `bun`, no `bunx`, no completions). Debug USE SHALL still produce a `bun-${PV}` path from whichever binary that USE built. When a compile-pin PV **is** the newest, a single `SLOT="0"` ebuild SHALL satisfy both roles (`bun-${PV}` exists and unversioned `bun` points at it).

#### Scenario: Latest owns unversioned bun

- **WHEN** overlay bun-bin newest non-live PV is `1.4.2` with `SLOT="0"`
- **THEN** the installed files include `/usr/bin/bun-1.4.2`, `/usr/bin/bun` → `bun-1.4.2`, and `/usr/bin/bunx` → `bun-1.4.2`

#### Scenario: Pin slot is versioned only

- **WHEN** overlay bun-bin also has kept pin PV `1.3.14` with `SLOT="1.3.14"`
- **THEN** that slot installs `/usr/bin/bun-1.3.14` and does not install `/usr/bin/bun`, `/usr/bin/bunx`, or completions named `bun`

#### Scenario: Pin equals latest is one ebuild

- **WHEN** the only compile-pin PV equals the newest bun-bin PV `1.4.2`
- **THEN** overlay has a single `bun-bin-1.4.2` ebuild with `SLOT="0"`
- **AND** `/usr/bin/bun-1.4.2` exists so compile-pin packages can invoke that name

### Requirement: Compile-pin Bun packages use exact bun-bin BDEPEND

A **compile-pin** Bun package is a `DepsAndAssets Bun` package whose overlay ebuild compiles a standalone Bun binary (`build.ts --compile` / `bun --compile`). `dev-util/opencode` SHALL be compile-pin (InstallTree packaging). When applying overlay ebuild changes for a planned PV of a compile-pin package, the program SHALL ensure `BDEPEND` contains `~dev-lang/bun-bin-<exact>` where `<exact>` is the probed exact pin for that PV (any Portage revision of that PV; `=` does not match `-rN`). The overlay ebuild contract SHALL invoke `bun-<exact>` (not unversioned `bun`) for that compile. The program SHALL NOT inject bun-bin into `RDEPEND` solely because the package is compile-pin.

#### Scenario: Opencode exact BDEPEND

- **WHEN** the opencode probe exact pin for a planned PV is `1.4.2`
- **THEN** after overlay rewrite `BDEPEND` contains `~dev-lang/bun-bin-1.4.2`

#### Scenario: Opencode compile uses versioned bun

- **WHEN** `src_compile` runs for `dev-util/opencode` whose exact pin is `1.4.2`
- **THEN** the compile invokes `bun-1.4.2 --bun` with `build.ts --single --skip-install --skip-ripgrep` and includes `--skip-web-ui` for headless builds

### Requirement: Compile-pin ebuild invokes bun-exact after apply rewrite

When applying overlay ebuild changes for a planned PV of a compile-pin Bun package, the program SHALL rewrite the ebuild body so compile (and test, when present) invocations of a versioned `bun-<X.Y.Z>` command become `bun-<exact>`, where `<exact>` is the probed exact pin for that PV. The rewrite SHALL keep `BDEPEND` as `~dev-lang/bun-bin-<exact>` as already required. Comments SHALL be left unchanged. The program SHALL NOT invent a compile cwd or `build.ts` path.

#### Scenario: Pin bump rewrites compile invocation

- **WHEN** the donor opencode ebuild compiles with `bun-1.3.14` and the planned exact pin is `1.4.2`
- **THEN** after overlay rewrite `src_compile` invokes `bun-1.4.2`
- **AND** `BDEPEND` contains `~dev-lang/bun-bin-1.4.2`

#### Scenario: Test phase uses the same versioned bun

- **WHEN** the donor opencode ebuild has `src_test` that invokes `bun test` or `bun-<old> test` and the planned exact pin is `1.4.2`
- **THEN** after overlay rewrite `src_test` invokes `bun-1.4.2 test` (not unversioned `bun`)

### Requirement: Versioned Bun rewrite leaves options unchanged

When the program rewrites `bun` commands in a compile-pin ebuild to `bun-<exact>`, it SHALL leave command options unchanged, including `--bun`.

#### Scenario: The --bun option is not a command

- **WHEN** the donor ebuild compiles with `bun-1.3.14 --bun ./script/build.ts` and the planned exact pin is `1.4.2`
- **THEN** after overlay rewrite the invocation is `bun-1.4.2 --bun ./script/build.ts`
- **AND** the ebuild does not contain `--bun-1.4.2`

### Requirement: Clone-time compile cwd and build.ts guard

For `dev-util/opencode` full-path materialization, after cloning the GitHub tag and before overlay write, the program SHALL parse the compile working directory from the donor ebuild (`cd` in `src_compile`) and SHALL hard-fail that PV if that directory does not exist in the clone or if `script/build.ts` is missing under that directory. The error SHALL name the missing path and the PV. The program SHALL NOT rewrite the compile cwd to a guessed replacement.

#### Scenario: Missing packages/opencode hard-fails

- **WHEN** the donor ebuild `cd`s to `packages/opencode` and the cloned tag has no `packages/opencode` directory
- **THEN** materialize/apply hard-fails before overlay commit
- **AND** the error names `packages/opencode`

#### Scenario: Missing build.ts hard-fails

- **WHEN** the donor ebuild compile cwd exists but `script/build.ts` is absent under that cwd
- **THEN** materialize/apply hard-fails before overlay commit

#### Scenario: Matching cwd proceeds

- **WHEN** the donor ebuild `cd`s to `packages/cli` and the clone contains `packages/cli/script/build.ts`
- **THEN** this guard does not hard-fail

### Requirement: Floor Bun packages use slot-zero bun-bin atoms

A Bun package that is not compile-pin SHALL use a greater-or-equal bun-bin atom slot-qualified to `0`: `>=dev-lang/bun-bin-<minimum>:0` where `<minimum>` is the probed Bun minimum for that PV. When the ebuild already declares bun-bin in `RDEPEND` (for example `RDEPEND="${BDEPEND}"`), that runtime atom SHALL use the same `:0` floor form so a pin slot without `/usr/bin/bun` cannot satisfy it. The program SHALL insert or replace the `dev-lang/bun-bin` atom accordingly and SHALL NOT remove unrelated dependency atoms.

#### Scenario: Ralph floor is slot zero

- **WHEN** ralph-tui probe minimum is `1.3.6` and the package is not compile-pin
- **THEN** after overlay rewrite `BDEPEND` contains `>=dev-lang/bun-bin-1.3.6:0`

#### Scenario: Ralph RDEPEND cannot be satisfied by a pin slot alone

- **WHEN** ralph-tui has `RDEPEND="${BDEPEND}"` with `>=dev-lang/bun-bin-1.3.6:0` and overlay has pin `1.3.14:1.3.14` plus latest `1.4.2:0`
- **THEN** the runtime atom is satisfied by `1.4.2:0` and is not treated as satisfied by the pin slot alone

### Requirement: engines.bun requirement probe

For each candidate PV used in bun runtime-lane planning or BDEPEND alignment, the program SHALL obtain a Bun **minimum** and, when the package is compile-pin, an **exact pin**, from the package’s root `package.json` at the corresponding GitHub tag (or equivalent fetch).

Minimum (all Bun packages): (1) if `engines.bun` is present and parseable, use that requirement; (2) else if `packageManager` matches `bun@X.Y.Z` (optional leading `v`; optional build metadata after `X.Y.Z` ignored), use `X.Y.Z`; (3) else the candidate is unreadable as specified by `runtime-lanes`: it is skipped with a warning when it is not in the overlay, and it hard-fails planning when it is. A tag without `package.json` (HTTP 404) is unreadable too. When a version is being built or its ebuild written, a missing minimum SHALL hard-fail that version. For `engines.bun`, parse minimum forms: bare `X.Y.Z`, optional leading `v`, or `>=X.Y.Z`. Complex ranges (`^`, `||`, `<`, `*`) SHALL be unparseable. When both `engines.bun` and `packageManager` are present and `engines.bun` is parseable, `engines.bun` SHALL win as the **minimum**.

Exact pin (compile-pin packages only): if `packageManager` matches `bun@X.Y.Z` (same parsing as above), that `X.Y.Z` is the exact pin even when `engines.bun` supplied a different minimum; else if `engines.bun` is a **bare** `X.Y.Z` (no range operator), that value is the exact pin; else hard-fail that compile-pin candidate. Runtime-lane ceilings and the materialize-image Bun gate SHALL continue to use the **minimum**, not the exact pin.

#### Scenario: ralph-tui style engines

- **WHEN** `package.json` has `"engines": { "bun": ">=1.3.6" }`
- **THEN** the required bun **minimum** used for ceilings, image gate, and floor BDEPEND is `1.3.6`

#### Scenario: packageManager fallback for opencode

- **WHEN** `package.json` omits parseable `engines.bun` and has `"packageManager": "bun@1.3.14"`
- **THEN** the required bun minimum is `1.3.14`
- **AND** for compile-pin opencode the exact pin is `1.3.14`

#### Scenario: engines.bun wins over packageManager

- **WHEN** `package.json` has `"engines": { "bun": ">=1.2.0" }` and `"packageManager": "bun@1.3.14"`
- **THEN** the required bun **minimum** is `1.2.0`
- **AND** for a compile-pin package the exact pin is `1.3.14`

#### Scenario: Missing both hard-fails plan

- **WHEN** planning reads a version that is in the overlay, and its `package.json` omits parseable `engines.bun` and omits a parseable `packageManager` `bun@X.Y.Z`
- **THEN** package planning hard-fails

#### Scenario: Newer version without a Bun requirement

- **WHEN** the newest version is not in the overlay, and its `package.json` has neither a parseable `engines.bun` nor a parseable `packageManager` `bun@X.Y.Z`
- **THEN** planning goes on to older versions and a warning names that version

### Requirement: Host Bun gate on full path

After determining the Bun **minimum** for a PV on the full materialize path, the program SHALL compare the materialize-image `bun` version to that minimum. If the image is strictly older, the program SHALL hard-fail that PV before `bun install` and SHALL NOT publish assets or mutate the overlay for that attempt. The reuse path SHALL NOT apply this gate. The program SHALL NOT require a host `bun` binary for this gate.

#### Scenario: Host too old

- **WHEN** engines require `1.3.6` and the materialize image Bun is older
- **THEN** full-path materialize hard-fails without publishing assets

### Requirement: Overlay bun-bin ceilings

Bun runtime-lane ceilings SHALL be read from `{overlay-path}/dev-lang/bun-bin` non-live ebuilds. Because overlay packages conventionally use tilde KEYWORDS only, plain ceilings MAY be absent so that only tilde lanes produce targets; KEYWORDS assembly SHALL still follow runtime-lanes rules.

#### Scenario: Tilde-only bun-bin

- **WHEN** bun-bin ebuilds declare only `~amd64` and `~arm64`
- **THEN** planned package KEYWORDS for a single collapsed PV may be `~amd64 ~arm64` without bare arches

### Requirement: ralph-tui enabled end-to-end

`dev-util/ralph-tui` SHALL use runtime lanes against overlay `dev-lang/bun-bin`, GitHub candidates under the shared candidate rule, deps asset publish/reuse, and overlay apply as specified for `DepsAndAssets Bun`. The package SHALL NOT soft-skip solely because deps assets are required.

#### Scenario: No longer unsupported

- **WHEN** policy is resolved and apply runs for an outdated `dev-util/ralph-tui`
- **THEN** the program does not soft-skip with reason unsupported deps assets

### Requirement: Opencode enabled end-to-end

`dev-util/opencode` SHALL use runtime lanes against overlay `dev-lang/bun-bin`, GitHub candidates under the shared candidate rule, Bun requirement probe (including `packageManager` fallback), deps-only assets publish/reuse, and overlay apply as specified for `DepsAndAssets Bun`. The package SHALL NOT soft-skip solely because deps assets are required. The hardcoded policy source SHALL be GitHub `anomalyco/opencode` with tag prefix `v`. The deps distfile for opencode SHALL use **InstallTree** packaging (not BunCache-only) so Portage compile does not require registry or GitHub network access. The program SHALL NOT require a models JSON companion distfile for opencode.

#### Scenario: No longer unsupported

- **WHEN** policy is resolved and apply runs for an outdated `dev-util/opencode`
- **THEN** the program does not soft-skip with reason unsupported deps assets

#### Scenario: Policy source and technique

- **WHEN** policy is resolved for `dev-util/opencode`
- **THEN** the source is GitHub `anomalyco/opencode` with prefix `v` and the technique is `DepsAndAssets Bun`

#### Scenario: InstallTree deps packaging

- **WHEN** full-path materialize succeeds for `dev-util/opencode` at a PV
- **THEN** the published `{pn}-{pv}-deps.tar.xz` contains a repo-relative install tree with `node_modules` (not only a top-level `bun-cache/` directory)

#### Scenario: No models companion required

- **WHEN** full-path materialize succeeds for `dev-util/opencode` at a PV
- **THEN** the program does not fetch models.dev
- **AND** the published release is not required to contain `{pn}-{pv}-models.json`

### Requirement: InstallTree packaging for opencode deps distfile

For `dev-util/opencode` full-path materialization of PV, after a successful image Bun gate and clone of the GitHub tag, the program SHALL run `bun install --frozen-lockfile` (network allowed during materialize) in the clone **inside the materialize container**, then create `{pn}-{pv}-deps.tar.xz` whose members are the **install tree** rooted at the repository root: all `node_modules` directories (and any additional workspace install artifacts required to build with `build.ts --skip-install`) with paths relative to that root. The tarball SHALL NOT be defined solely as a top-level `bun-cache/` directory. Packaging SHALL use the hermetic tar/xz rules specified by `hermetic-asset-materialize` (`XZ_OPT` from its pack xz threads requirement) and SHALL verify the final deps path is an xz-compressed stream (hard-fail if not). Failure of install or packaging SHALL hard-fail the PV before assets publish.

#### Scenario: Deps basename unchanged

- **WHEN** InstallTree packaging succeeds for PN `opencode` at PV `2.0.3`
- **THEN** the output file is still named `opencode-2.0.3-deps.tar.xz`

#### Scenario: Install tree has node_modules

- **WHEN** the deps tarball is listed after InstallTree packaging for opencode
- **THEN** members include a `node_modules` path under the repository root layout

#### Scenario: Install failure hard-fails

- **WHEN** `bun install` fails during full materialize for opencode
- **THEN** the PV hard-fails without publishing a partial deps release

#### Scenario: InstallTree deps pack uses extreme multi-thread xz

- **WHEN** the manager packs an InstallTree deps tarball for opencode
- **THEN** the pack process uses `XZ_OPT` containing `-T` equal to the resolved `--xz-threads` value and `-9e` (hermetic-asset-materialize)

### Requirement: Opencode web UI availability by package version

The `dev-util/opencode` ebuild for PV 2.5.1 SHALL declare `+webui` and honor both settings. For PVs from 2.6.0 onward, the ebuild SHALL omit `webui` from effective `IUSE` and build headless with `--skip-web-ui` without requiring a Rune Web bundle. The policy SHALL follow the target PV when `update` copies a donor ebuild.

#### Scenario: Revision preserves the working UI

- **WHEN** Portage reads the metadata for `opencode-2.5.1-r1`
- **THEN** the web UI is enabled by default and the operator can disable it

#### Scenario: Bump crosses the Rune Web boundary

- **WHEN** `update` generates an opencode 2.6.0 or later ebuild from the 2.5.1 revision
- **THEN** the generated package metadata has no `webui` flag
- **AND** the default compile succeeds under `network-sandbox` with only the source and InstallTree distfiles

#### Scenario: Subsequent bumps remain headless

- **WHEN** `update` generates a newer opencode ebuild from a headless 2.6.0 or later donor
- **THEN** the resulting ebuild still omits `webui` from effective `IUSE` and passes `--skip-web-ui`

### Requirement: Opencode Portage compile is offline for dependency install

The overlay ebuild contract for `dev-util/opencode` SHALL unpack the InstallTree deps tarball onto the source tree (`${S}`) and SHALL NOT run `bun install` (or equivalent registry install) during Portage phases that run under `network-sandbox`. Compile SHALL `cd` to `packages/cli` and SHALL use the preinstalled tree with `bun-<exact> --bun ./script/build.ts --single --skip-install --skip-ripgrep`, where `<exact>` is the compile-pin bun-bin PV. Compile SHALL export `OPENCODE_VERSION` to the package PV, `OPENCODE_CHANNEL=prod`, and `NODE_OPTIONS=--max-old-space-size=4096`. Compile MAY set `OPENCODE_DISABLE_MODELS_FETCH=1` for the Portage phase. Compile SHALL NOT require `MODELS_DEV_API_JSON` or a models distfile. The program’s published deps asset and ebuild contract together SHALL make emerge succeed without compile-time access to npm registry or GitHub for dependency resolution.

#### Scenario: No bun install in compile

- **WHEN** an operator builds `dev-util/opencode` under FEATURES including `network-sandbox`
- **THEN** the ebuild does not invoke `bun install` to resolve dependencies from the network

#### Scenario: Build uses skip-install

- **WHEN** `src_compile` runs for opencode 2.5.1 with its default `+webui` and exact pin `1.4.4`
- **THEN** the compile `cd`s to `packages/cli` and invokes `bun-1.4.4` with `build.ts --single --skip-install` against the unpacked install tree
- **AND** the build omits `--skip-web-ui` and embeds the browser application

#### Scenario: Skip web UI flag

- **WHEN** `src_compile` runs for opencode 2.5.1 with `-webui` and exact pin `1.4.4`
- **THEN** the compile passes `--skip-web-ui` and builds without the browser application
- **AND** the invocation omits the obsolete `--skip-embed-web-ui` option

### Requirement: Opencode Portage install preserves Bun-compiled binary and sandbox-safe completions

The overlay ebuild contract for `dev-util/opencode` SHALL install the Bun-compiled `opencode` binary from `packages/cli/dist/cli-*/bin/opencode` without ELF strip that corrupts the embed payload. The ebuild SHALL declare `RESTRICT="strip"` (or an equivalent Portage mechanism that prevents stripping that binary), merged with the test-gate token. The installed `/usr/bin/opencode` SHALL be a wrapper that exports `OPENCODE_DISABLE_AUTOUPDATE=1` and execs the compiled ELF; the wrapper SHALL NOT export `OPENCODE_DISABLE_MODELS_FETCH`. When generating optional shell completions by executing the installed binary under Portage `sandbox`, the ebuild SHALL allow the binary’s write to Linux ftrace’s trace marker (for example `addwrite /sys/kernel/debug/tracing` before running `opencode --completions`) so install does not fail with a sandbox access violation. Completions SHALL be generated with `opencode --completions bash`, `opencode --completions zsh`, and `opencode --completions fish` when the corresponding IUSE flags are enabled (`bash-completion`, `zsh-completion`, `fish-completion`). After a successful install, `opencode --version` SHALL report the package PV (from `OPENCODE_VERSION` / compile-time define), not the host Bun toolchain version alone.

#### Scenario: No strip on bun-compiled binary

- **WHEN** the opencode ebuild is installed under default Portage FEATURES that would otherwise strip ELF files
- **THEN** the installed compiled ELF is not stripped in a way that reduces it to bare Bun behavior

#### Scenario: Version reports package PV

- **WHEN** an operator runs `opencode --version` after a successful emerge of `dev-util/opencode` at PV `2.0.3`
- **THEN** the output contains `2.0.3` (not solely the host `bun --version` string)

#### Scenario: Completions under sandbox

- **WHEN** `src_install` generates bash, zsh, or fish completions by running `opencode --completions` under FEATURES including `sandbox`
- **THEN** install does not fail with an ACCESS DENIED write to `/sys/kernel/debug/tracing/trace_marker`

#### Scenario: Autoupdate disabled at runtime

- **WHEN** an operator runs the installed `/usr/bin/opencode` TUI or background service
- **THEN** `OPENCODE_DISABLE_AUTOUPDATE` is set in the process environment
- **AND** `OPENCODE_DISABLE_MODELS_FETCH` is not forced by the wrapper

### Requirement: Opencode build uses the system ripgrep

The `dev-util/opencode` ebuild SHALL build without downloading or embedding a ripgrep executable, by passing `--skip-ripgrep` to every `build.ts` invocation. The ebuild SHALL list `sys-apps/ripgrep` in `RDEPEND` so the installed program finds `rg` on `PATH`.

#### Scenario: Compile without network

- **WHEN** `src_compile` runs for an opencode version whose `build.ts` embeds ripgrep by default and the build has no network
- **THEN** the compile succeeds without requesting a ripgrep archive

#### Scenario: Both web UI settings skip ripgrep

- **WHEN** opencode 2.5.1 is compiled with `USE=webui` or with `USE=-webui`
- **THEN** the `build.ts` invocation includes `--skip-ripgrep`

#### Scenario: Headless releases skip ripgrep

- **WHEN** opencode 2.6.0 or later is compiled without a `webui` flag
- **THEN** the same `build.ts` invocation includes `--skip-ripgrep` and `--skip-web-ui`

#### Scenario: Version bump keeps the flag

- **WHEN** `update` writes a new opencode PV from a donor ebuild that passes `--skip-ripgrep`
- **THEN** the new ebuild passes `--skip-ripgrep` in the same invocations

### Requirement: BunCache assets hold the Linux packages of every CPU

For `DepsAndAssets Bun` packages that use **BunCache** packaging, the packed `bun-cache/` SHALL contain the lockfile's Linux packages for every CPU, not only those for the machine that builds the asset.

#### Scenario: One asset serves amd64 and arm64

- **WHEN** bun cache construction runs on an amd64 host for `ralph-tui` at PV `0.12.0`, whose lockfile has `@opentui/core-linux-x64` and `@opentui/core-linux-arm64`
- **THEN** the packed `bun-cache/` contains the native library of both packages

#### Scenario: Other operating systems are left out

- **WHEN** the same lockfile also has macOS and Windows packages
- **THEN** the packed `bun-cache/` does not contain their native libraries

### Requirement: Opencode asset serves amd64 and arm64

The `dev-util/opencode` deps asset SHALL contain the lockfile's Linux packages for amd64 and arm64, whichever machine builds the asset, and no packages that are only for another CPU or operating system. The source and the asset together SHALL be enough to build the program on either architecture without network access.

#### Scenario: Asset built on amd64

- **WHEN** full-path materialization runs on an amd64 host for a PV whose lockfile has `@opencode/pty-linux-x64-gnu` and `@opencode/pty-linux-arm64-gnu`
- **THEN** the asset contains both packages

#### Scenario: Offline build on arm64

- **WHEN** the ebuild's compile command runs on arm64 without network, with only the source and the asset
- **THEN** it builds an arm64 `opencode`

#### Scenario: Other processors are left out

- **WHEN** the lockfile also has `@parcel/watcher-linux-arm-glibc` and `@parcel/watcher-darwin-arm64`
- **THEN** the asset contains neither

### Requirement: Opencode asset holds only the packages of its compile folder

The `dev-util/opencode` deps asset SHALL contain the packages that the repository root and the donor ebuild's compile working directory depend on, directly or through other packages and workspace folders. Packages that only other workspace folders need SHALL be left out. The compile working directory SHALL be checked in the clone before any package is installed.

#### Scenario: Package of another folder

- **WHEN** the donor ebuild compiles in `packages/cli` and only `packages/desktop` depends on a package
- **THEN** the asset does not contain that package

#### Scenario: Donor ebuild names another folder

- **WHEN** the donor ebuild's `src_compile` changes to `packages/app`
- **THEN** the asset contains the packages that `packages/app` depends on

#### Scenario: Missing folder

- **WHEN** the clone has no `packages/cli` and the donor ebuild compiles there
- **THEN** the PV hard-fails before any package is installed, and the error names `packages/cli`

### Requirement: Opencode's arm64 program is built before packing

After installing the packages and before packing them, full-path materialization of `dev-util/opencode` SHALL build the arm64 program from them in the materialize container, on any host. If the build fails or does not produce an arm64 program, the PV SHALL hard-fail before packing, and the error SHALL say that the arm64 build failed and include the end of its output. The built program SHALL NOT be run, packed, or published.

#### Scenario: arm64 files are missing

- **WHEN** the installed packages lack `@opencode/pty-linux-arm64-gnu`
- **THEN** the PV hard-fails with an error that says the arm64 build failed and names that package
- **AND** no archive is packed and nothing is published

#### Scenario: Build produces no arm64 program

- **WHEN** the build exits `0` but its output folder has no arm64 executable
- **THEN** the PV hard-fails before packing

#### Scenario: Build succeeds

- **WHEN** the arm64 build succeeds
- **THEN** the archive holds the same files as it would without the check

#### Scenario: Reused release

- **WHEN** a PV uses the reuse path
- **THEN** no arm64 build runs

### Requirement: Bun phases are the functions that the shell defines

When the program reads or rewrites `src_compile` or `src_test` of a compile-pin Bun package, it SHALL use the function that the shell defines under that name. Text in a comment, in quotes or in a here-document SHALL NOT count as a function. Comments inside the function SHALL stay as they are, and a `#` that does not start a comment SHALL NOT end the code of its line.

#### Scenario: Comment that names a phase

- **WHEN** the donor ebuild has the comment `# src_compile() { ... }` above the real `src_compile`, which runs `cd packages/cli` and `bun-1.3.14`, and the planned exact pin is `1.4.2`
- **THEN** after overlay rewrite the real `src_compile` invokes `bun-1.4.2`
- **AND** the compile working directory is `packages/cli`
- **AND** the comment is unchanged

#### Scenario: Hash sign inside a variable

- **WHEN** a line of `src_compile` is `local v=${PV#v} && bun-1.3.14 run build` and the planned exact pin is `1.4.2`
- **THEN** after overlay rewrite that line invokes `bun-1.4.2 run build`
