# Spec Delta

## MODIFIED Requirements

### Requirement: Global prefix install and PATH wrapper

Install SHALL use `npm --offline --global --prefix` under `${ED}/usr` (openspec-style) so `node-gyp` is on `PATH`. `/usr/bin/node-gyp` SHALL be a wrapper (or the installed bin plus a wrapper that `exec`s it) that, unless already set, exports `npm_config_nodedir=${EPREFIX}/usr`, `npm_config_python=${EPREFIX}/usr/bin/python3`, and `PYTHON=${EPREFIX}/usr/bin/python3`, where `EPREFIX` is the prefix the package was built for (empty on a native install). The wrapper SHALL NOT set `npm_config_offline`. The package SHALL keep node-gyp’s vendored gyp-next tree from the npm tarball. The ebuild SHALL NOT `RDEPEND` `dev-build/gyp`.

#### Scenario: PATH entry after emerge

- **WHEN** the package is emerged
- **THEN** `/usr/bin/node-gyp` exists and is executable
- **AND** `node-gyp --version` from `PATH` prints a line containing `13.0.0`

#### Scenario: Wrapper defaults nodedir and python

- **WHEN** `node-gyp` is invoked on a native install with those variables unset
- **THEN** the process environment includes `npm_config_nodedir=/usr` and `npm_config_python=/usr/bin/python3`

## ADDED Requirements

### Requirement: node-gyp wrapper follows the installed prefix

Every absolute path the installed `node-gyp` wrapper uses, including the `node-gyp.js` entrypoint it runs and its nodedir and python defaults, SHALL be under the `EPREFIX` the package was built for. The wrapper SHALL NOT depend on `EPREFIX` being set at run time. On a native install the wrapper SHALL be the same as an unprefixed build.

#### Scenario: Gentoo Prefix install

- **WHEN** the package is installed in a prefix at `/home/prefix/gentoo` and `node-gyp --version` runs with `EPREFIX` unset
- **THEN** the wrapper runs `/home/prefix/gentoo/usr/lib64/node_modules/node-gyp/bin/node-gyp.js` (or the `lib` directory npm used)
- **AND** the command prints the package version

#### Scenario: Prefix defaults

- **WHEN** `node-gyp` runs in that prefix with `npm_config_nodedir`, `npm_config_python` and `PYTHON` unset
- **THEN** the process environment includes `npm_config_nodedir=/home/prefix/gentoo/usr` and `npm_config_python=/home/prefix/gentoo/usr/bin/python3`

#### Scenario: Native install

- **WHEN** the package is installed with an empty `EPREFIX`
- **THEN** the wrapper runs the entrypoint under `/usr/lib*/node_modules/node-gyp` and defaults nodedir to `/usr`
