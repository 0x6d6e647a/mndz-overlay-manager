# uv-deps-assets Specification

## Purpose

Uv `DepsAndAssets` packs a committed `uv.lock` into one offline deps tarball and records the real Git tag on each source archive URL.

## Requirements

### Requirement: Uv ecosystem under DepsAndAssets

The program SHALL support `DepsAndAssets` with ecosystem `Uv`. Policy SHALL carry an optional lock subdirectory relative to the repository root; unset means `uv.lock` at the root. Apply SHALL dispatch Uv materialization, the frozen-sync slot probe, the Python slot atom, and `dev-lang/python` runtime lanes for this ecosystem.

#### Scenario: Root lock uses the Uv path

- **WHEN** policy uses `DepsAndAssets` with ecosystem `Uv` and no lock subdirectory
- **THEN** planning reads `uv.lock` at the repository root and uses Python runtime lanes

### Requirement: Missing uv.lock hard-fails

When `uv.lock` is absent at the policy path for a `DepsAndAssets Uv` package, planning SHALL hard-fail that package. The program SHALL NOT create or refresh a lock by running `uv lock`.

#### Scenario: Absent lock fails planning

- **WHEN** a candidate tag has no `uv.lock` at the policy path
- **THEN** planning fails for that package and does not write a lock file

### Requirement: Parser accepts uv.lock documents

The parser SHALL accept a `uv.lock` document at version 1, revision 2 or later, including registry distributions, file hashes, environment markers, dependency groups, and dependencies from git, a directory, an archive, a workspace or an editable path. A document the parser cannot read SHALL hard-fail the package.

#### Scenario: Revisions 2 and 3

- **WHEN** a lock is version 1 at revision 2 or revision 3 and uses package entries
- **THEN** the parser accepts the document

#### Scenario: Later revision

- **WHEN** a lock is version 1 at revision 5 and uses package entries
- **THEN** the parser accepts the document

#### Scenario: Git or path dependency

- **WHEN** a package entry is a git dependency or a path dependency
- **THEN** the parser accepts that entry

#### Scenario: Archive entry without a download URL

- **WHEN** a package entry comes from a local archive and records a hash but no URL
- **THEN** the parser accepts that entry

### Requirement: Parser accepts Windows-only lock entries

The parser SHALL accept a lock entry whose dependency edges are gated only by Windows markers. Acceptance SHALL NOT require that entry to be packed.

#### Scenario: Windows-only entry stays in the lock model

- **WHEN** a distribution is required only under a Windows platform marker
- **THEN** parsing succeeds and packing is not required to include that distribution

### Requirement: Linux closure omits Windows-only distributions

The packer SHALL pack distributions required for a Linux install of the runtime dependencies and the dev dependency groups at the chosen Python slot. It SHALL omit a distribution whose incoming edges are all Windows platform markers. It SHALL keep a distribution that also has an unconditional or non-Windows edge.

#### Scenario: Windows-only distribution omitted

- **WHEN** a distribution is required only by a Windows platform marker
- **THEN** the deps tarball does not contain that distribution

#### Scenario: Shared distribution packed

- **WHEN** a distribution is required both unconditionally and by a Windows marker
- **THEN** the deps tarball contains that distribution

### Requirement: Sdists and cargo vendor trees

The deps tarball SHALL contain source distributions for the packed closure and SHALL NOT contain manylinux wheels for those distributions. When a packed Rust source distribution has no `vendor/` directory, the tarball SHALL include a `cargo vendor` tree for that distribution.

#### Scenario: Unvendored Rust sdist

- **WHEN** a packed Rust source distribution ships without a `vendor/` directory
- **THEN** the deps tarball includes a cargo vendor tree for it

### Requirement: Build-backend sdists

The deps tarball SHALL contain a source distribution for every PEP 517 `build-system.requires` entry of a packed distribution, resolved at the chosen Python slot. Each distinct requirement list SHALL be resolved on its own. A packed distribution with no `[build-system]` table SHALL contribute `setuptools` and `wheel`. The tarball SHALL NOT contain wheels for those backends. The ebuild SHALL leave build isolation on and SHALL NOT depend on those backends as Gentoo packages.

#### Scenario: Backend closure is packed

- **WHEN** a packed distribution declares `build-system.requires`
- **THEN** the deps tarball contains an sdist for each distribution that requirement list resolves to
- **AND** the ebuild does not name that backend as a Gentoo dependency
- **AND** the install does not pass `--no-build-isolation`

#### Scenario: Missing build-system table

- **WHEN** a packed distribution has no `[build-system]` table
- **THEN** the deps tarball contains sdists for `setuptools` and `wheel`

### Requirement: Backend planner files stay in the unit work directory

When the materialize container resolves a build-system requirement list, the program SHALL create the requirements file, the dry-run venv, and the PyPI sdist-url script under that unit's work directory. The program SHALL NOT give the container a path that exists only on the host.

#### Scenario: Dry-run files are on the work mount

- **WHEN** the container dry-runs a build-system requirement list
- **THEN** the requirements file and the venv are under the unit work directory

#### Scenario: PyPI lookup script is on the work mount

- **WHEN** the container looks up a backend sdist URL
- **THEN** the helper script is under the unit work directory

### Requirement: Frozen sync does not author a lock

Packing SHALL use a frozen install that refuses to update `uv.lock`. That install SHALL pass `--python` the slot runtime-lanes chose for that PV and SHALL set `UV_PYTHON_DOWNLOADS=never`. A lock whose recorded project version differs from `pyproject.toml` SHALL still pack when that frozen install succeeds. The program SHALL NOT run `uv lock` to repair it.

#### Scenario: Stale lock still packs

- **WHEN** frozen sync succeeds and `uv lock --check` would report that the lock needs an update
- **THEN** packing succeeds and the committed `uv.lock` is left unchanged

### Requirement: Uv distfile name

For package name PN and version PV without revision, the program SHALL name the Uv distfile `{pn}-{pv}-deps.tar.xz` and the assets release `{pn}-{pv}`. Names SHALL use the overlay package name.

#### Scenario: codex-as-mcp deps name

- **WHEN** publishing assets for package `codex-as-mcp` at PV `2026.2.2.1`
- **THEN** the distfile basename is `codex-as-mcp-2026.2.2.1-deps.tar.xz` and the release tag is `codex-as-mcp-2026.2.2.1`

### Requirement: Source archive records the real tag

When rewriting a Uv ebuild, the upstream source archive URL SHALL use `archive/refs/tags/<tag>.tar.gz`, where `<tag>` is the git tag that parsed to that PV. The program SHALL find that URL in `SRC_URI`. The same text in a comment SHALL stay as it is and SHALL NOT count as the URL. The assets deps URL SHALL stay parameterized with `${PV}`. The program SHALL NOT replace `<tag>` with a `v${PV}` or `${PV}` spelling that is not that tag.

#### Scenario: Unprefixed tag

- **WHEN** the tag that parsed to PV `2026.2.2.1` is `2026.2.2.1`
- **THEN** the archive URL contains `refs/tags/2026.2.2.1.tar.gz`
- **AND** the assets deps URL contains `codex-as-mcp-${PV}`

#### Scenario: Prefixed tag

- **WHEN** the tag that parsed to PV `2026.6.29.1` is `v2026.6.29.1`
- **THEN** the archive URL contains `refs/tags/v2026.6.29.1.tar.gz`

#### Scenario: Old URL in a comment

- **WHEN** a comment above `SRC_URI` contains `refs/tags/v2026.2.2.1.tar.gz`, `SRC_URI` contains the same URL, and the tag that parsed to PV `2026.6.29.1` is `v2026.6.29.1`
- **THEN** the URL in `SRC_URI` contains `refs/tags/v2026.6.29.1.tar.gz`
- **AND** the comment is unchanged

### Requirement: Rewrite sets the Python slot atom

When rewriting a Uv ebuild, the program SHALL set the Python dependency to `dev-lang/python:<slot>` and `PYTHON_COMPAT` to that slot alone, where `<slot>` is the slot runtime-lanes chose for that PV. The program SHALL rewrite each `/usr/bin/python<major>.<minor>` interpreter path outside of comments to `/usr/bin/python<slot>`. Donor `IUSE` and `src_test` SHALL be preserved. The remainder of `src_install` SHALL be preserved. A free-threaded token such as `python3_13t` SHALL stay.

#### Scenario: Slot atom follows the chosen slot

- **WHEN** apply writes a Uv PV whose chosen slot is `3.14`
- **THEN** the ebuild depends on `dev-lang/python:3.14`
- **AND** `PYTHON_COMPAT` names `python3_14` only
- **AND** donor `IUSE` and `src_test` remain

#### Scenario: Venv interpreter follows the chosen slot

- **WHEN** apply writes a Uv PV whose chosen slot is `3.13` and the donor creates the venv with `/usr/bin/python3.14`
- **THEN** the ebuild depends on `dev-lang/python:3.13`
- **AND** `PYTHON_COMPAT` names `python3_13` only
- **AND** the venv interpreter path is `/usr/bin/python3.13`
- **AND** donor `IUSE` and `src_test` remain

#### Scenario: Interpreter path in a comment

- **WHEN** the donor has the comment `# /usr/bin/python3.13 has no pip` and a command that runs `/usr/bin/python3.13`, and the chosen slot is `3.14`
- **THEN** the command runs `/usr/bin/python3.14`
- **AND** the comment is unchanged

### Requirement: Offline emerge of the packed closure

The published deps tarball SHALL be sufficient for the ebuild to install the locked closure with no network access. The emerge that consumes the tarball SHALL NOT fetch distribution files from the network.

#### Scenario: Emerge does not fetch distributions

- **WHEN** the ebuild installs a Uv package from the deps tarball
- **THEN** the install does not contact a package index or a source forge for those distributions

### Requirement: Parser accepts dynamic versions and forked names

The parser SHALL accept a project entry that records no version, and several entries for one name at different versions.

#### Scenario: Project with a dynamic version

- **WHEN** the project computes its version at build time, so its lock entry has no `version`
- **THEN** the parser accepts the document and planning continues

#### Scenario: One name at two versions

- **WHEN** a lock holds one distribution at two versions for different Python versions
- **THEN** the parser accepts both entries

### Requirement: Packed versions are the installed versions

For each distribution that the frozen install selects, the deps tarball SHALL contain the source distribution of the installed version. When the lock has no entry for that name and version, packing SHALL fail with an error that names both.

#### Scenario: One name locked at two versions

- **WHEN** the lock holds `forked` at `1.0.0` for Python below 3.13 and at `2.0.0` from 3.13 on, and the chosen slot is `3.13`
- **THEN** the deps tarball contains the source distribution of `forked` `2.0.0`
- **AND** it does not contain `forked` `1.0.0`

#### Scenario: Installed version is not in the lock

- **WHEN** the frozen install reports a name and version that no lock entry has
- **THEN** packing fails with an error that names the distribution and the version

### Requirement: Dependencies from outside a package index are refused

When the frozen install selects a dependency from git, a directory, an archive, a workspace member or an editable path, packing SHALL fail before it downloads a source distribution. The error SHALL name every such dependency and say where it comes from, or give its path when the install reports only a path. A lock entry that the install does not select SHALL NOT fail packing.

#### Scenario: Git dependency is selected

- **WHEN** the frozen install of a Uv package selects `tool` from a git repository
- **THEN** packing fails with an error that names `tool` and says that it comes from git
- **AND** no source distribution is downloaded

#### Scenario: Workspace member is selected

- **WHEN** the frozen install selects the workspace member at `libs/member`
- **THEN** packing fails with an error that contains that path

#### Scenario: Git dependency is not selected

- **WHEN** the lock has a git dependency that is needed only on Windows
- **THEN** packing continues without it

### Requirement: Source distribution hashes are verified

Each downloaded source distribution SHALL match a SHA-256 before the program unpacks or changes it. For a locked distribution that is the hash in the lock. For a build backend it is the hash that the package index records for the file. A mismatch or a missing hash SHALL hard-fail packing with an error that names the file, and the program SHALL NOT publish a tarball.

#### Scenario: Locked file does not match

- **WHEN** a downloaded source distribution differs from the hash in `uv.lock`
- **THEN** packing fails with an error that names the file, and no deps tarball is published

#### Scenario: Backend file does not match

- **WHEN** the downloaded source distribution of a build backend differs from the hash that the package index records
- **THEN** packing fails with an error that names the file, and no deps tarball is published

#### Scenario: Rust distribution is checked before vendoring

- **WHEN** a Rust source distribution needs a `cargo vendor` tree
- **THEN** the downloaded file is verified first, and `cargo vendor` does not run when it does not match

### Requirement: A failed Uv packing step ends packing

When a step of Uv packing fails, the program SHALL fail the package with that step's error. It SHALL NOT run a later step, and it SHALL NOT report a deps tarball.

#### Scenario: One backend download fails

- **WHEN** two build backends have to be downloaded and the first download fails
- **THEN** packing fails with the error of the first download
- **AND** the second download does not start

#### Scenario: Frozen sync fails

- **WHEN** `uv sync --frozen` fails for the chosen slot
- **THEN** packing fails with uv's error, and nothing is downloaded or packed

### Requirement: Uv build requirements are read as TOML

The packer SHALL read `build-system.requires` from the `pyproject.toml` of a packed distribution by the rules of TOML, whatever form the table has. A `pyproject.toml` that is not valid TOML, or whose build-system table has no list of strings under `requires`, SHALL fail packing with an error that names the distribution. Only a distribution without that table SHALL contribute `setuptools` and `wheel`.

#### Scenario: Header with spaces

- **WHEN** a packed distribution has the header `[ build-system ]` and requires `hatchling`
- **THEN** the deps tarball contains an sdist of `hatchling`
- **AND** `setuptools` is not added for that distribution

#### Scenario: Table name inside a text

- **WHEN** the description of a packed distribution is a multi-line string that contains the line `[build-system]`, and its real table requires `flit_core`
- **THEN** the deps tarball contains an sdist of `flit_core`

#### Scenario: Broken file

- **WHEN** the `pyproject.toml` of a packed distribution is not valid TOML
- **THEN** packing fails with an error that names the distribution

### Requirement: Lines of the installed list are read whole

Each line that the frozen install reports SHALL give exactly one distribution or an error that quotes the line. A name or version with other text around it SHALL be an error.

#### Scenario: Text after the version

- **WHEN** the installed list has the line `a==1 # note`
- **THEN** packing fails with an error that quotes that line
