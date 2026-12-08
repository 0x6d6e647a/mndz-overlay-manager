# Spec Delta

## MODIFIED Requirements

### Requirement: cargo-llvm-cov donor body survives Cargo rewrite

A Cargo rewrite of `dev-util/cargo-llvm-cov` SHALL preserve `IUSE`, `RESTRICT`, `RDEPEND`, `BDEPEND`, the `/usr/bin/cargo-llvm-cov` wrapper install, the donor's `src_prepare` including its wrapper prefix step and any `test-helper` path rewrite, `src_test` including the `trybuild` and `ui_test` skips, and `QA_FLAGS_IGNORED`. The rewrite SHALL still update the PV filename, `KEYWORDS`, `RUST_MIN_VER`, `CRATES`, `GIT_CRATES`, the generated crate-license block, and the assets `SRC_URI`.

#### Scenario: Bump keeps the wrapper and the test phase

- **WHEN** apply rewrites the `0.9.0` donor into PV `0.9.1`
- **THEN** the new ebuild still installs the wrapper at `/usr/bin/cargo-llvm-cov` and the binary at `/usr/libexec/cargo-llvm-cov/cargo-llvm-cov`
- **AND** `src_test` still skips `trybuild` and `ui_test`
- **AND** `src_prepare` still rewrites the `test-helper` git pin to a local path
- **AND** `RDEPEND` still includes unslotted `llvm-core/llvm`

#### Scenario: Bump drops the git crate

- **WHEN** apply rewrites the `0.9.2-r1` donor into PV `0.9.4`, whose lock has no git packages
- **THEN** the new ebuild declares no `GIT_CRATES`
- **AND** `src_prepare` keeps the guarded `test-helper` rewrite and the wrapper prefix step unchanged
- **AND** the wrapper install and `src_test` are unchanged
