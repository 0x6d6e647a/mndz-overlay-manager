# Spec Delta

## ADDED Requirements

### Requirement: BunCache assets hold the Linux packages of every CPU

For `DepsAndAssets Bun` packages that use **BunCache** packaging, the packed `bun-cache/` SHALL contain the lockfile's Linux packages for every CPU, not only those for the machine that builds the asset. **InstallTree** packages SHALL NOT be affected.

#### Scenario: One asset serves amd64 and arm64

- **WHEN** bun cache construction runs on an amd64 host for `ralph-tui` at PV `0.12.0`, whose lockfile has `@opentui/core-linux-x64` and `@opentui/core-linux-arm64`
- **THEN** the packed `bun-cache/` contains the native library of both packages

#### Scenario: Other operating systems are left out

- **WHEN** the same lockfile also has macOS and Windows packages
- **THEN** the packed `bun-cache/` does not contain their native libraries
