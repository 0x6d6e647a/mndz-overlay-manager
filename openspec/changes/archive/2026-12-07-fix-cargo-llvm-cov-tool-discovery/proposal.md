# Proposal

## Why

`update` cannot ship `dev-util/cargo-llvm-cov` 0.9.4. Upstream moved its `test-helper` dev-dependency from a git pin to crates.io, and the ebuild's `src_prepare` still requires the git entry, so the native smoke gate fails in the prepare phase.

Fixing that alone would only move the failure to the prefix gate. The LLVM wrapper names absolute `/usr` paths, which do not exist in a Gentoo Prefix. A user report from a prefix on Amazon Linux 2 also shows that the wrapper ignores the LLVM tools bundled with the selected Rust. It rejects a working rustup setup whenever the matching Gentoo LLVM slot is missing.

## What Changes

- Publish a `dev-util/cargo-llvm-cov-0.9.2-r1` overlay revision, which the updater uses as the template for 0.9.4:
  - `src_prepare` rewrites the `test-helper` git pin only when `GIT_CRATES` declares it.
  - The wrapper's paths follow the installed prefix.
  - The wrapper leaves tool selection to upstream when the selected Rust bundles its LLVM tools, and otherwise uses the matching Gentoo LLVM slot.
  - When neither supplies the tools, the wrapper starts the real program instead of failing. `--version`, `--help` and upstream's rustup install prompt work again.
- Add a smoke check that fails when the installed `cargo llvm-cov` ignores LLVM tools bundled with the selected Rust.
- Add a manager regression test for a `cargo-llvm-cov` bump that drops `GIT_CRATES`.
- Run `update` for `dev-util/cargo-llvm-cov` so 0.9.4 passes the native and prefix gates and is published.
- Publish `0.9.4-r1`, which removes the unused `test-helper` block and the empty `${CARGO_CRATE_URIS}` line.

## Non-goals

- Tying the `llvm-core/llvm` dependency to Rust's LLVM version. It stays unslotted, and the existing handoff keeps that item open.
- Patching upstream's tool discovery, or honoring a `rustc` that is set only in a Cargo configuration file.
- Having the manager remove the `test-helper` block or an empty `${CARGO_CRATE_URIS}` line.
- Running package test phases in the smoke gate.
- Fixing wordcraft or the other packages held by the same run.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `dev-util-cargo-llvm-cov-seed`: the wrapper follows the installed prefix, prefers the selected Rust's bundled tools, and defers to upstream when it finds none. The `test-helper` rewrite applies only to a git pin.
- `cargo-crates-assets`: a `cargo-llvm-cov` rewrite also covers a release that drops `GIT_CRATES`, and no longer requires the donor to have a `test-helper` rewrite.
- `smoke-checks`: the `cargo-llvm-cov` definition gains a bundled-tools check.

## Impact

- **Manager:** the `cargo-llvm-cov` definition in `src/Smoke/Definitions.hs`, tests, and the README paragraph that names the package as a `GIT_CRATES` user. No update logic changes.
- **Overlay (sibling `mndz-overlay` repository):** the `dev-util/cargo-llvm-cov` ebuild, `files/cargo-llvm-cov`, Manifest and md5-cache. `0.9.2-r1` must be pushed before `update` runs, because `update` refuses an overlay that is ahead of its upstream.
- **Users:** with rustup selected, coverage uses rustup's bundled LLVM tools instead of a Gentoo slot. Anyone who syncs between the commits rebuilds the package up to three times.
- **Dependencies, CLI and configuration:** unchanged.
