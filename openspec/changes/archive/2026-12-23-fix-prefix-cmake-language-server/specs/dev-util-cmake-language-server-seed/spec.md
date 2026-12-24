# Spec Delta

## RENAMED Requirements

- FROM: `### Requirement: Package identity and seed version`
- TO: `### Requirement: Package identity`

- FROM: `### Requirement: Deps asset for the seed`
- TO: `### Requirement: Deps asset`

- FROM: `### Requirement: Seed closure is the dev sync set`
- TO: `### Requirement: Deps closure is the dev sync set`

- FROM: `### Requirement: Seed uses Python 3.12`
- TO: `### Requirement: One chosen Python slot`

- FROM: `### Requirement: KEYWORDS follow the Python 3.12 arch set`
- TO: `### Requirement: KEYWORDS follow the chosen Python slot`

## MODIFIED Requirements

### Requirement: Package identity

The package SHALL be `dev-util/cmake-language-server`, built from GitHub `regen100/cmake-language-server`. The upstream tag for a package version SHALL be `v` followed by that version. Package `SLOT` SHALL be `0`.

#### Scenario: Seed filename and tag

- **WHEN** version `0.1.11` is in the overlay
- **THEN** the ebuild path is `dev-util/cmake-language-server/cmake-language-server-0.1.11.ebuild`, with an `-rN` suffix when the ebuild was revised
- **AND** the upstream tag for that ebuild is `v0.1.11`

### Requirement: Source archive uses the prefixed tag

The ebuild's primary `SRC_URI` SHALL fetch `https://github.com/regen100/cmake-language-server/archive/refs/tags/<tag>.tar.gz`, where `<tag>` is the version's `v`-prefixed tag, and SHALL rename that distfile onto `${P}.tar.gz`.

#### Scenario: Archive URL spelling

- **WHEN** the ebuild for version `0.1.11` is inspected
- **THEN** `SRC_URI` contains `refs/tags/v0.1.11.tar.gz`

### Requirement: Deps asset

A deps tarball named `cmake-language-server-<version>-deps.tar.xz` SHALL be published to `mndz-overlay-assets` as release tag `cmake-language-server-<version>`, with `b3`, `sha256`, and `sha512` checksum sidecars. The ebuild SHALL reference that release with an assets `SRC_URI` parameterized by `${PV}`.

#### Scenario: Assets URL form

- **WHEN** the ebuild is inspected
- **THEN** it contains `https://github.com/0x6d6e647a/mndz-overlay-assets/releases/download/cmake-language-server-${PV}/cmake-language-server-${PV}-deps.tar.xz`

### Requirement: Deps closure is the dev sync set

The deps tarball SHALL contain one pure wheel for each locked distribution that `pdm sync -G dev` installs at the chosen Python slot, except `coverage`. It SHALL contain the locked `coverage` sdist and no `coverage` wheel. It SHALL contain a `setuptools` artifact and a `pdm-backend` wheel. It SHALL NOT contain a lint-only distribution.

#### Scenario: Coverage is an sdist

- **WHEN** the `0.1.11` deps tarball is listed
- **THEN** it contains the `coverage` `7.4.4` sdist
- **AND** it contains no `coverage` wheel
- **AND** it contains pure wheels for `pygls` `1.3.1`, `lsprotocol` `2023.0.1`, `cattrs` `23.2.3`, `attrs` `23.2.0`, `pytest` `8.1.1`, `pytest-datadir` `1.5.0`, `pytest-cov` `5.0.0`, `cmakelang` `0.6.13`, `six` `1.16.0`, `iniconfig` `2.0.0`, `packaging` `24.0`, and `pluggy` `1.4.0`

#### Scenario: Lint tools are absent

- **WHEN** the deps tarball is listed
- **THEN** it contains no `mypy`, `black`, `flake8`, or `isort` distribution

### Requirement: One chosen Python slot

The ebuild SHALL depend on `dev-lang/python:<slot>` and SHALL set `PYTHON_COMPAT` to that slot only, where `<slot>` is the Python slot chosen for the package version. It SHALL NOT depend on `dev-python/pygls` or `dev-python/lsprotocol` from another repository.

#### Scenario: Slot atom

- **WHEN** an ebuild whose chosen slot is `3.13` is inspected
- **THEN** it depends on `dev-lang/python:3.13`
- **AND** `PYTHON_COMPAT` names `python3_13` only
- **AND** it does not depend on `dev-python/pygls`

### Requirement: Private venv at a fixed path

The installed virtualenv SHALL be at `${EPREFIX}/usr/lib/cmake-language-server`, where `EPREFIX` is the prefix the package was built for (empty on a native install), and SHALL NOT be moved after install. Its interpreter SHALL be `${EPREFIX}/usr/bin/python<slot>` for the chosen slot, and `pdm` SHALL NOT download CPython. `/usr/bin/cmake-language-server` SHALL be a symlink to the virtualenv console script. `BDEPEND` SHALL include `dev-python/pdm`.

#### Scenario: Version command

- **WHEN** the package is emerged and `cmake-language-server --version` is run
- **THEN** the output contains `cmake-language-server` followed by the package version without its revision

#### Scenario: Venv path is stable

- **WHEN** the package is emerged
- **THEN** the console script starts the interpreter under `${EPREFIX}/usr/lib/cmake-language-server`, either from its shebang or from a `/bin/sh` launcher when the build path is too long for one
- **AND** no virtualenv is installed under a path that was later moved

### Requirement: Prod sync installs the project offline

The install SHALL replace the source named `pypi` with a `find_links` directory of the unpacked deps files. `PDM_BUILD_SCM_VERSION` SHALL be `${PV}` for `pdm sync --prod`, and that sync SHALL include the project. The install SHALL NOT contact a package index.

#### Scenario: Prod sync stays local

- **WHEN** the package is emerged
- **THEN** `pdm sync --prod` installs the project and the locked runtime distributions from the deps directory
- **AND** the install does not contact a package index

### Requirement: Prod sync targets the image virtualenv

`src_install` SHALL point `pdm use` at the interpreter inside the image virtualenv and SHALL run `pdm sync --prod --no-editable` into that virtualenv. The install SHALL NOT leave the project only in a `${S}/.venv`.

#### Scenario: Console script is in the image virtualenv

- **WHEN** the package is emerged
- **THEN** `/usr/lib/cmake-language-server/bin/cmake-language-server` exists
- **AND** the installed package does not import from the Portage work directory

### Requirement: format USE flag

`IUSE` SHALL include `+format`. When `format` is enabled, the install SHALL add the locked `cmakelang` `0.6.13` and `six` `1.16.0` artifacts to the runtime virtualenv and SHALL symlink `/usr/bin/cmake-format` to that virtualenv's `cmake-format`. When `format` is disabled, the runtime virtualenv SHALL NOT contain those two distributions and `/usr/bin/cmake-format` SHALL NOT be installed.

#### Scenario: Format default installs the script

- **WHEN** the package is emerged with default USE
- **THEN** `/usr/bin/cmake-format` exists and runs from the runtime virtualenv

#### Scenario: Format off omits the script

- **WHEN** the package is emerged with `USE=-format`
- **THEN** `/usr/bin/cmake-format` is not installed
- **AND** the runtime virtualenv does not contain `cmakelang`

### Requirement: CMake is a runtime dependency

The ebuild SHALL `RDEPEND` and `BDEPEND` on `dev-build/cmake`. The language server and `src_test` SHALL be able to execute `cmake`.

#### Scenario: CMake atom

- **WHEN** the ebuild is inspected
- **THEN** `RDEPEND` and `BDEPEND` include `dev-build/cmake`

### Requirement: KEYWORDS follow the chosen Python slot

`KEYWORDS` SHALL be the tilde form of each arch that the chosen Python slot keywords. They SHALL NOT include a bare arch token or `-*`.

#### Scenario: Tilde keywords

- **WHEN** the ebuild is inspected
- **THEN** `KEYWORDS` includes `~amd64` and `~arm64`
- **AND** `KEYWORDS` does not include bare `amd64` or `-*`

## ADDED Requirements

### Requirement: Install follows the installed prefix

In a Gentoo Prefix, every path the installed launchers, the virtualenv configuration and the interpreter link name SHALL be under `EPREFIX`, except the `/bin/sh` of a launcher. No installed text file or link SHALL name the Portage image directory. The commands SHALL NOT depend on `EPREFIX` being set at run time.

#### Scenario: Gentoo Prefix install

- **WHEN** the package is installed in a prefix at `/home/prefix/gentoo` and both commands run with `EPREFIX` unset
- **THEN** `cmake-language-server` and `cmake-format` run the interpreter under `/home/prefix/gentoo/usr/lib/cmake-language-server`
- **AND** that interpreter links to the chosen slot's Python under `/home/prefix/gentoo/usr/bin`

#### Scenario: Native install

- **WHEN** the package is installed with an empty `EPREFIX`
- **THEN** the launchers, links and virtualenv configuration name plain `/usr` paths

### Requirement: Build leaves the live Python tree alone

`src_install` and `src_test` SHALL run `pdm` from a private copy of `pdm`, `packaging` and `dep_logic` in the build directory, so that bytecode is written there. Neither phase SHALL write to the live system's Python directories, with or without the Portage sandbox. Default USE flags of `dev-python/pdm` SHALL be enough.

#### Scenario: Prefix build without the sandbox

- **WHEN** the package is built in a prefix where `pdm` is installed only for a Python slot other than the virtualenv's
- **THEN** no file is added under that prefix's `/usr/lib/python<version>` directories

#### Scenario: Native build under the sandbox

- **WHEN** the package is built with the Portage sandbox on
- **THEN** the merge succeeds without a predicted or denied write under the live Python directories

### Requirement: Build stops when pdm bypasses the private copy

Before the first `pdm` command of a phase, the build SHALL check that `pdm`, `packaging` and `dep_logic` resolve to the private copy. When one does not, the build SHALL stop with a message that names the module and the path it resolved to.

#### Scenario: Lookup changes in a later pdm

- **WHEN** `packaging` resolves to the live Python tree
- **THEN** the build stops before `pdm` runs
- **AND** the message names `packaging` and that path

## REMOVED Requirements

### Requirement: Host pdm bytecode writes are predicted

**Reason**: `addpredict` only hides denied writes when the Portage sandbox is on. A prefix build has no sandbox, so the writes succeeded.
**Migration**: `pdm` runs from a private copy; see "Build leaves the live Python tree alone".

### Requirement: Seed makes the next release observable

**Reason**: It describes an overlay that holds only the `0.1.10` ebuild, which no longer exists.
**Migration**: `update-source` covers the comparable tags, and `update-apply` covers target names and version pins.
