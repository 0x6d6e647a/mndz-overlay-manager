# Spec Delta

## ADDED Requirements

### Requirement: cargo-llvm-cov smoke uses bundled LLVM tools

The `dev-util/cargo-llvm-cov` definition SHALL include an offline check, independent of its version and coverage checks, that measures a new crate with a simulated compiler that bundles its own `llvm-cov` and `llvm-profdata`. The check SHALL run with `LLVM_COV` and `LLVM_PROFDATA` unset, and SHALL pass only when the measurement exits `0` and ran both bundled tools.

#### Scenario: Bundled tools are used

- **WHEN** the installed `cargo llvm-cov` measures the crate with the simulated compiler
- **THEN** the check passes in native and prefix runs

#### Scenario: Bundled tools are ignored

- **WHEN** the installed wrapper selects the matching Gentoo LLVM slot although the selected compiler bundles its own tools
- **THEN** the bundled-tools check fails even though the measurement succeeds
- **AND** the version and coverage checks are unaffected
