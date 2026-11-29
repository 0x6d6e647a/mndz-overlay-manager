# Spec Delta

## ADDED Requirements

### Requirement: sccache policy

The hardcoded policy map SHALL set `dev-util/sccache` to `DepsAndAssets` Cargo with provenance `CargoCratesIo`, GitHub source `mozilla`/`sccache`, tag prefix `v`, no lock subdirectory, and no package subdirectory. The runtime-lane arch allowlist SHALL be exactly `amd64`, `arm64`, `ppc64`, and `loong`.

#### Scenario: Policy lookup

- **WHEN** policy is resolved for `dev-util/sccache`
- **THEN** the technique is `DepsAndAssets` Cargo with provenance `CargoCratesIo`
- **AND** the source is GitHub `mozilla`/`sccache` with tag prefix `v`
- **AND** there is no lock subdirectory and no package subdirectory
- **AND** the runtime-lane arch allowlist is `amd64`, `arm64`, `ppc64`, `loong`

### Requirement: sccache donor body survives Cargo rewrite

A Cargo rewrite of `dev-util/sccache` SHALL preserve `IUSE`, `RESTRICT`, conditional dependencies, the backend and distributed feature selection, the system-versus-bundled zstd selection, the install of the program, shims, and services, `src_test` with its skip list, and `QA_FLAGS_IGNORED`. It SHALL NOT touch files under the package `files/` directory.

#### Scenario: Bump keeps the USE contract

- **WHEN** apply rewrites the `0.20.0` donor into PV `0.20.1`
- **THEN** the new ebuild still declares every backend flag, `dist-client`, `dist-server`, `+system-zstd`, `symlink`, and `test`
- **AND** the install still provides `/usr/bin/sccache`
- **AND** the primary source line remains the crates.io download for `${PV}`

#### Scenario: Service files untouched

- **WHEN** the rewrite completes
- **THEN** the files under `dev-util/sccache/files/` are byte-identical to before the rewrite

### Requirement: sccache rewrite refreshes generated fields

A Cargo rewrite of `dev-util/sccache` SHALL still update the PV filename, `KEYWORDS`, `RUST_MIN_VER`, `CRATES`, the generated crate-license block, and the assets `SRC_URI`. `KEYWORDS` SHALL stay within the policy arch allowlist.

#### Scenario: Keywords stay inside the allowlist

- **WHEN** the rewrite recomputes `KEYWORDS` for PV `0.20.1`
- **THEN** every keyword is one of `~amd64`, `~arm64`, `~loong`, `~ppc64`
