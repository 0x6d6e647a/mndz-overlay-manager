# Spec Delta

## ADDED Requirements

### Requirement: README documents the shared compile cache layout

`README.md` SHALL document that both smoke types use `mndz-smoke-compile-cache`, which parts of a package's cache are shared and which are per type, the prefix's private fallback, that `--reset-compile-cache` resets both types, the layout version and that older builds must not use a converted volume, that `mndz-smoke-prefix-compile-cache` is retired, and that prefix builds use the profile's compiler flags once.

#### Scenario: Operator upgrades from per-type volumes

- **WHEN** an operator reads `README.md` after the first command emptied the compile cache for the new layout
- **THEN** it explains that every package cache starts empty once, that older builds must not be run against the volume, and that `mndz-smoke-prefix-compile-cache` can be removed

#### Scenario: Operator sees the fallback warning

- **WHEN** an operator reads `README.md` after a command warned that prefix runs use private Go and Rust results
- **THEN** it explains what the shared results need from the host and that runs still pass or fail as before

## MODIFIED Requirements

### Requirement: README documents the prefix smoke type

`README.md` SHALL document:
- `--type native|prefix|all` and the `[native]`/`[prefix]` result labels;
- what the prefix type checks: a RAP Gentoo Prefix on CentOS 7;
- the prefix image tag, its bootstrap and refresh layers, and that the first build takes hours;
- `--reset-prefix-image`, prefix-unsupported skips, and the supported architectures;
- `mndz-smoke-prefix-binpkgs` and the retired `mndz-smoke-prefix-compile-cache`;
- the stale bootstrap pin warning.

#### Scenario: Operator sees the stale-pin warning

- **WHEN** an operator reads `README.md` after seeing the stale bootstrap pin warning
- **THEN** it explains that the warning does not fail commands and that bumping the pin is a contributor change

#### Scenario: Operator reads prefix image cost

- **WHEN** an operator reads the prefix section of `README.md`
- **THEN** it states that the first prefix image build takes several hours and when the bootstrap is rebuilt
