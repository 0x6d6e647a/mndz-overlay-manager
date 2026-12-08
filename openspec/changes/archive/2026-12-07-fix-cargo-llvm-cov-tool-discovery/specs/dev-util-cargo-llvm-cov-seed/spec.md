# Spec Delta

## ADDED Requirements

### Requirement: Wrapper follows the installed prefix

Every absolute path the installed wrapper uses, including its interpreter, the real binary, and the LLVM slot directory, SHALL be under the `EPREFIX` the package was built for. The wrapper SHALL NOT depend on `EPREFIX` being set at run time.

#### Scenario: Gentoo Prefix install

- **WHEN** the package is installed in a prefix at `/home/prefix/gentoo` and `cargo llvm-cov` runs with `EPREFIX` unset
- **THEN** the wrapper starts `/home/prefix/gentoo/usr/libexec/cargo-llvm-cov/cargo-llvm-cov`
- **AND** it looks for LLVM slots under `/home/prefix/gentoo/usr/lib/llvm`

#### Scenario: Conventional install

- **WHEN** the package is installed with an empty `EPREFIX`
- **THEN** the wrapper starts `/usr/libexec/cargo-llvm-cov/cargo-llvm-cov` and looks for LLVM slots under `/usr/lib/llvm`

### Requirement: Wrapper selects LLVM tools for the compiler

The wrapper SHALL leave an LLVM variable the caller set unchanged. When the selected compiler bundles both `llvm-cov` and `llvm-profdata` in its host tools directory, the wrapper SHALL set neither variable, so upstream uses the bundled tools. Otherwise it SHALL set each unset variable to the tool in the Gentoo LLVM slot for the LLVM major that compiler reports, when the slot supplies every tool left unset.

#### Scenario: Unset variables follow rustc

- **WHEN** `/usr/bin/cargo-llvm-cov` runs, neither `LLVM_COV` nor `LLVM_PROFDATA` is set, and the selected compiler bundles no LLVM tools
- **THEN** the real binary sees both variables pointing at `llvm-cov` and `llvm-profdata` under `/usr/lib/llvm/<major>/bin` for the LLVM major reported by that compiler's `-vV`

#### Scenario: Bundled tools come before the Gentoo slot

- **WHEN** the selected compiler bundles `llvm-cov` and `llvm-profdata`, and both LLVM variables are unset
- **THEN** coverage uses the bundled tools, whether or not the matching Gentoo slot is installed

#### Scenario: Caller values win

- **WHEN** the wrapper runs with both `LLVM_COV` and `LLVM_PROFDATA` already set
- **THEN** those values are unchanged when the real binary starts

#### Scenario: One caller value

- **WHEN** only `LLVM_COV` is set, the selected compiler bundles no LLVM tools, and the matching Gentoo slot has `llvm-profdata`
- **THEN** `LLVM_COV` is unchanged and `LLVM_PROFDATA` names the tool in that slot

### Requirement: Wrapper compiler selection

The compiler the wrapper queries SHALL be the one named by `RUSTC`, else by `CARGO_BUILD_RUSTC`, else `rustc` on `PATH`.

#### Scenario: Compiler override

- **WHEN** `RUSTC` names a compiler other than the first `rustc` on `PATH`
- **THEN** the LLVM tools are selected for the compiler that `RUSTC` names

### Requirement: Missing LLVM tools defer to upstream

When neither the selected compiler nor its matching Gentoo LLVM slot supplies the tools the caller left unset, or the compiler cannot be queried, the wrapper SHALL start the real binary with `LLVM_COV` and `LLVM_PROFDATA` as the caller left them.

#### Scenario: Version works without LLVM tools

- **WHEN** `cargo-llvm-cov llvm-cov --version` runs with no `rustc` on `PATH` and neither LLVM variable set
- **THEN** it exits successfully and reports the installed version

#### Scenario: Coverage without tools still fails

- **WHEN** `cargo llvm-cov` measures a crate and no LLVM tools can be found by the wrapper or by upstream
- **THEN** it exits non-zero with upstream's error

### Requirement: Registry-only test is skipped

For releases that have the `dep_coverage` test, `src_test` SHALL skip it. That test needs dependencies in Cargo's registry directory, and Portage builds from vendored crates.

#### Scenario: Dependency coverage test

- **WHEN** Portage runs `src_test` for `0.9.4-r1`
- **THEN** the `cargo test` invocation skips `dep_coverage` in addition to `trybuild` and `ui_test`

## MODIFIED Requirements

### Requirement: Offline git dev-dependency

When `GIT_CRATES` declares `test-helper`, `src_prepare` SHALL rewrite the `test-helper` git dependency in `Cargo.toml` to the unpacked `GIT_CRATES` directory before Cargo runs, and SHALL fail the build when that git pin is absent from `Cargo.toml`. When `GIT_CRATES` does not declare `test-helper`, `src_prepare` SHALL leave the dependency unchanged. An offline build SHALL NOT clone `test-helper`.

#### Scenario: Path rewrite before compile

- **WHEN** Portage prepares the unpacked tag of a release whose `GIT_CRATES` declares `test-helper`
- **THEN** `Cargo.toml` names a path to the unpacked `test-helper` tree
- **AND** that path is the `GIT_CRATES` commit directory
- **AND** Cargo does not clone `https://github.com/taiki-e/test-helper.git`

#### Scenario: Helper comes from crates.io

- **WHEN** Portage prepares 0.9.4, whose lock takes the helper from crates.io and whose ebuild declares no `GIT_CRATES`
- **THEN** the prepare phase succeeds without changing the helper dependency
- **AND** the build uses the helper from the crates tarball

### Requirement: Gated upstream test phase

`src_test` SHALL run only when the `test` USE flag is enabled. Before `cargo test`, the phase SHALL make the unpacked source a git work tree that tracks `tests/fixtures/crates`, including fixture dotfiles, and SHALL apply the same LLVM tool lookup, with the same prefix paths, as the installed wrapper. `cargo test` SHALL skip `trybuild` and `ui_test`. `BDEPEND` SHALL include `test? ( dev-vcs/git )`. The phase SHALL succeed with network access disabled.

#### Scenario: Offline test phase

- **WHEN** Portage runs `src_test` for this package with the `test` USE flag enabled and network access disabled
- **THEN** the phase exits successfully
- **AND** the `cargo test` invocation skips `trybuild` and `ui_test`

#### Scenario: Tests stay off by default

- **WHEN** the package is emerged without the `test` USE flag
- **THEN** Portage does not run `src_test`

## REMOVED Requirements

### Requirement: LLVM tool lookup

**Reason**: It ignored LLVM tools bundled with the selected compiler, and made the wrapper fail when the matching Gentoo slot was missing, even for `--version` and for a working rustup toolchain.
**Migration**: Replaced by "Wrapper selects LLVM tools for the compiler", "Wrapper compiler selection" and "Missing LLVM tools defer to upstream". Callers that set `LLVM_COV` and `LLVM_PROFDATA` need no change.
