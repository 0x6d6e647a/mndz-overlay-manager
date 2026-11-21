## MODIFIED Requirements

### Requirement: Run header records build identity

The `run_start` event SHALL include a `build` object with the package version, the git revision the binary was built from, whether tracked files differed from that revision at build time, the build flavor (`dev`, `release`, `coverage-dev`, `coverage-release`, or `unknown`), the GHC version, and the SHA-256 of the running executable file. When the revision is not known at build time, it SHALL be recorded as `unknown`.

#### Scenario: Release build header

- **WHEN** a binary built with the release flavor from a clean checkout records a run
- **THEN** `build.flavor` is `release`, `build.git_dirty` is `false`, and `build.git_rev` is that commit's full hash
- **AND** `build.exe_sha256` is the SHA-256 of the executable that ran

#### Scenario: Stale revision is detectable

- **WHEN** two runs report the same `build.git_rev` from executables with different contents
- **THEN** their `build.exe_sha256` values differ

## ADDED Requirements

### Requirement: Shared scheduler waits are spans

Execution, nested work, pack, disk admission and gate dependency waits SHALL emit slot.wait spans with kind and capacity, ending on acquisition or termination of the wait. Use jobs for execution slots, pack for compression, disk with device and byte demand for admission, and gate-dependency with the dependency package for gate waits.

#### Scenario: Pack slot contention is visible

- **WHEN** two units are ready to pack at the same time during `update`
- **THEN** one unit has a `slot.wait` span with kind `pack` whose duration covers the other unit's compression

#### Scenario: Gate slot wait is visible

- **WHEN** two units reach their gates at the same time during `--jobs 1 update`
- **THEN** one unit has a `slot.wait` span with kind `jobs` whose duration covers the other unit's gated runs

#### Scenario: Dependency wait is visible

- **WHEN** `codex-acp` waits at its gate for `dev-util/codex`
- **THEN** `codex-acp` has a `slot.wait` span with kind `gate-dependency` that names `dev-util/codex`

### Requirement: Smoke storage observations

Smoke and update SHALL record relevant filesystem free space and per-gate storage observations when available. Runtime smoke snapshots and builds remain outside the hard staging estimate. Attribute ENOSPC to the package and gate or standalone run.

#### Scenario: Concurrent smoke consumes storage

- **WHEN** a gated build exhausts container storage
- **THEN** the affected package’s gate reports its disk failure and recorded observations remain available


## REMOVED Requirements

### Requirement: Waits for parallel slots are spans

**Reason**: Replaced by Shared scheduler waits are spans.
**Migration**: Follow the shared slot and tool limits specified in cli-concurrency.
