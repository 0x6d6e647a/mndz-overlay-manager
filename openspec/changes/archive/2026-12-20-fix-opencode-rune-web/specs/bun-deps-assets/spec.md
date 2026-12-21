# Spec Delta

## ADDED Requirements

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

## MODIFIED Requirements

### Requirement: Compile-pin Bun packages use exact bun-bin BDEPEND

A **compile-pin** Bun package is a `DepsAndAssets Bun` package whose overlay ebuild compiles a standalone Bun binary (`build.ts --compile` / `bun --compile`). `dev-util/opencode` SHALL be compile-pin (InstallTree packaging). When applying overlay ebuild changes for a planned PV of a compile-pin package, the program SHALL ensure `BDEPEND` contains `~dev-lang/bun-bin-<exact>` where `<exact>` is the probed exact pin for that PV (any Portage revision of that PV; `=` does not match `-rN`). The overlay ebuild contract SHALL invoke `bun-<exact>` (not unversioned `bun`) for that compile. The program SHALL NOT inject bun-bin into `RDEPEND` solely because the package is compile-pin.

#### Scenario: Opencode exact BDEPEND

- **WHEN** the opencode probe exact pin for a planned PV is `1.4.2`
- **THEN** after overlay rewrite `BDEPEND` contains `~dev-lang/bun-bin-1.4.2`

#### Scenario: Opencode compile uses versioned bun

- **WHEN** `src_compile` runs for `dev-util/opencode` whose exact pin is `1.4.2`
- **THEN** the compile invokes `bun-1.4.2 --bun` with `build.ts --single --skip-install --skip-ripgrep` and includes `--skip-web-ui` for headless builds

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
