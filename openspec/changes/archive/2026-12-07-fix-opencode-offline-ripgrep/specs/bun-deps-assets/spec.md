# Spec Delta

## ADDED Requirements

### Requirement: Opencode build uses the system ripgrep

The `dev-util/opencode` ebuild SHALL build without downloading or embedding a ripgrep executable, by passing `--skip-ripgrep` to every `build.ts` invocation. The ebuild SHALL list `sys-apps/ripgrep` in `RDEPEND` so the installed program finds `rg` on `PATH`.

#### Scenario: Compile without network

- **WHEN** `src_compile` runs for an opencode version whose `build.ts` embeds ripgrep by default and the build has no network
- **THEN** the compile succeeds without requesting a ripgrep archive

#### Scenario: Both web UI settings skip ripgrep

- **WHEN** opencode is compiled with `USE=webui` or with `USE=-webui`
- **THEN** the `build.ts` invocation includes `--skip-ripgrep`

#### Scenario: Version bump keeps the flag

- **WHEN** `update` writes a new opencode PV from a donor ebuild that passes `--skip-ripgrep`
- **THEN** the new ebuild passes `--skip-ripgrep` in the same invocations

### Requirement: Versioned Bun rewrite leaves options unchanged

When the program rewrites `bun` commands in a compile-pin ebuild to `bun-<exact>`, it SHALL leave command options unchanged, including `--bun`.

#### Scenario: The --bun option is not a command

- **WHEN** the donor ebuild compiles with `bun-1.3.14 --bun ./script/build.ts` and the planned exact pin is `1.4.2`
- **THEN** after overlay rewrite the invocation is `bun-1.4.2 --bun ./script/build.ts`
- **AND** the ebuild does not contain `--bun-1.4.2`

## MODIFIED Requirements

### Requirement: Compile-pin Bun packages use exact bun-bin BDEPEND

A **compile-pin** Bun package is a `DepsAndAssets Bun` package whose overlay ebuild compiles a standalone Bun binary (`build.ts --compile` / `bun --compile`). `dev-util/opencode` SHALL be compile-pin (InstallTree packaging). When applying overlay ebuild changes for a planned PV of a compile-pin package, the program SHALL ensure `BDEPEND` contains `~dev-lang/bun-bin-<exact>` where `<exact>` is the probed exact pin for that PV (any Portage revision of that PV; `=` does not match `-rN`). The overlay ebuild contract SHALL invoke `bun-<exact>` (not unversioned `bun`) for that compile. The program SHALL NOT inject bun-bin into `RDEPEND` solely because the package is compile-pin.

#### Scenario: Opencode exact BDEPEND

- **WHEN** the opencode probe exact pin for a planned PV is `1.4.2`
- **THEN** after overlay rewrite `BDEPEND` contains `~dev-lang/bun-bin-1.4.2`

#### Scenario: Opencode compile uses versioned bun

- **WHEN** `src_compile` runs for `dev-util/opencode` whose exact pin is `1.4.2`
- **THEN** the compile invokes `bun-1.4.2 --bun` with `build.ts --single --skip-install --skip-ripgrep` (and optional `--skip-web-ui` when `-webui`)
