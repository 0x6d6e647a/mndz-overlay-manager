# dev-util-ralph-tui-seed Specification

## Purpose

Product truth for the `dev-util/ralph-tui` overlay package: which files and modules it installs so it runs offline natively and in a Gentoo Prefix, how it starts, and its license, USE flag and architecture rules.

## Requirements

### Requirement: Installed layout

The package SHALL install the program under `/usr/lib/ralph-tui`: `package.json`, `node_modules/`, and `dist/` holding `cli.js`, `assets/` and `skills/`. It SHALL NOT install `cli.js` in `/usr/bin`.

#### Scenario: Bundled files are found

- **WHEN** the package is emerged and `ralph-tui skills list` and `ralph-tui info` are run
- **THEN** the bundled skills are listed
- **AND** the reported version is the package version without its revision

#### Scenario: Bundled theme

- **WHEN** `ralph-tui` starts with `--theme dracula`
- **THEN** the theme loads from the installed package

### Requirement: Runtime modules are installed

The package SHALL install these modules under `node_modules/`: `react`, `react-reconciler`, `scheduler`, `web-tree-sitter`, `@opentui/core`, `@opentui/react`, and the `@opentui/core-linux-<cpu>` package for the build architecture. It SHALL NOT install the rest of the build's `node_modules`. The build SHALL stop and name the module when one of them is missing.

#### Scenario: Offline start

- **WHEN** `ralph-tui --version` runs without network and with an empty Bun cache
- **THEN** it exits `0` and prints the package version without its revision

#### Scenario: Listed module is missing

- **WHEN** a build's `node_modules` lacks `scheduler`
- **THEN** the build stops before anything is merged and names `scheduler`

### Requirement: Launcher

`/usr/bin/ralph-tui` SHALL be a shell script that runs the installed `cli.js` with the `bun` of the same installation, using `${EPREFIX}` paths for both, and passes its arguments unchanged. It SHALL NOT pass `--no-install`, which would stop user plugins from getting modules that Bun downloads for them.

#### Scenario: Prefix install

- **WHEN** the package is installed in a prefix at `/home/prefix/gentoo`
- **THEN** the launcher runs `/home/prefix/gentoo/usr/bin/bun` on `/home/prefix/gentoo/usr/lib/ralph-tui/dist/cli.js`

#### Scenario: Arguments with spaces

- **WHEN** a user runs `ralph-tui run --prd "my plan.json"`
- **THEN** the program receives `my plan.json` as one argument

### Requirement: Build is offline

The build SHALL resolve every dependency from the package's deps asset and SHALL NOT contact a package registry.

#### Scenario: Build under network-sandbox

- **WHEN** the package is built with `FEATURES=network-sandbox`
- **THEN** the build succeeds with only the source archive and the deps asset

### Requirement: Architectures follow the deps asset

`KEYWORDS` SHALL list only architectures whose UI library is in the deps asset the ebuild fetches. The build SHALL stop on an unsupported architecture, or when the library for the build architecture is missing.

#### Scenario: Both libraries in the asset

- **WHEN** the deps asset holds the amd64 and arm64 UI libraries
- **THEN** `KEYWORDS` may contain `~amd64` and `~arm64`

#### Scenario: Library missing at build time

- **WHEN** an arm64 build uses a deps asset without `@opentui/core-linux-arm64`
- **THEN** the build stops and names that package

### Requirement: Prebuilt UI library is installed unmodified

The package SHALL install upstream's prebuilt `libopentui.so` without stripping it and SHALL declare it as prebuilt to Portage's QA checks.

#### Scenario: Library matches the asset

- **WHEN** the package is emerged with Portage's default stripping
- **THEN** the installed `libopentui.so` is byte-identical to the one in the deps asset
- **AND** the build log has no QA notice about that file

### Requirement: License covers the shipped code

`LICENSE` SHALL name the licenses of the program and of the code bundled with it: `MIT BSD ISC Unicode-3.0 ZLIB`.

#### Scenario: Default license settings

- **WHEN** a user with `ACCEPT_LICENSE="@FREE"` emerges the package with default USE flags
- **THEN** the package's own license does not block the install

### Requirement: Sound clips are optional

The bundled sound clips SHALL be installed only with the `ralph-sounds` USE flag, which SHALL be off by default and described in `metadata.xml`. With the flag, `LICENSE` SHALL add `all-rights-reserved` and `RESTRICT` SHALL add `bindist`.

#### Scenario: Default install

- **WHEN** the package is emerged with `USE=-ralph-sounds`
- **THEN** no `.wav` file is installed
- **AND** the `ralph` notification sound logs a missing-file warning and the program continues

#### Scenario: Flag enabled

- **WHEN** a user accepts `all-rights-reserved` and emerges the package with `USE=ralph-sounds`
- **THEN** the clips are installed under `/usr/lib/ralph-tui/dist/assets/sounds`
