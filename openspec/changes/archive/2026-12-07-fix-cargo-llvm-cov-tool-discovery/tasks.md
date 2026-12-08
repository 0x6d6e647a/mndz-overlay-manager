# Tasks

## 1. Manager checks and docs

- [x] 1.1 Add a donor test in `test/Test/EbuildEdit.hs` for a `0.9.2-r1`-shaped `cargo-llvm-cov` body whose `GIT_CRATES` declaration is gone. Assert that the result declares no `GIT_CRATES`, and that the guarded `test-helper` block, the wrapper prefix step, the wrapper install and `src_test` are unchanged. Verify with `just test cargo-llvm-cov`.
- [x] 1.2 Add the offline `bundled-tools` check from the design to `cargoLlvmCovDef` in `src/Smoke/Definitions.hs`. Cover it in `test/Test/SmokeDefinitions.hs`: it passes when the measurement succeeds with both markers, it fails without affecting `version` and `coverage` when the measurement fails or a marker is missing, and it does not attach the network. Verify with `just test Smoke`.
- [x] 1.3 Update the README paragraph on Cargo packages that still use `GIT_CRATES` so that it no longer names `dev-util/cargo-llvm-cov` as one. Verify that no other project doc describes the package that way.
- [x] 1.4 Run `openspec validate fix-cargo-llvm-cov-tool-discovery --strict` and `just check`. Verify that both pass.

## 2. Overlay revision 0.9.2-r1

Complete these steps in the sibling `mndz-overlay` repository.

- [x] 2.1 Rewrite the lookup in `files/cargo-llvm-cov` as designed. Verify with `sh -n`, and by running the lookup against a compiler with bundled tools, a compiler without them, a `RUSTC` override, one and both LLVM variables set, and no compiler.
- [x] 2.2 Rename `cargo-llvm-cov-0.9.2.ebuild` to `cargo-llvm-cov-0.9.2-r1.ebuild`. Guard the `test-helper` rewrite, inherit `prefix`, and use one prefix-adjusted copy of the wrapper in `src_install` and `src_test`. Regenerate the Manifest and md5-cache. Verify that the diff contains only `dev-util/cargo-llvm-cov` and its md5-cache entries, and that the Manifest `DIST` lines are unchanged.
- [x] 2.3 Commit the revision as `dev-util/cargo-llvm-cov: 0.9.2-r1` after the operator confirms, then run `just run smoke --type all dev-util/cargo-llvm-cov` in the manager. Verify that `version`, `coverage` and `bundled-tools` pass in every native and prefix lane.
- [x] 2.4 Have the operator run the test phase of `0.9.2-r1` with `USE=test FEATURES=test`. Verify that it succeeds and still skips `trybuild` and `ui_test`.
- [x] 2.5 Have the operator install `0.9.2-r1` on the host. Measure a new library with rustup's Rust and again with Gentoo's Rust, with both LLVM variables unset. Verify from the verbose output that the first run uses rustup's bundled tools and the second uses the matching `/usr/lib/llvm` slot.
- [x] 2.6 Push the overlay commit after the operator confirms. Verify that the overlay branch matches its upstream.

## 3. Publish the new version

- [x] 3.1 Run `just run update dev-util/cargo-llvm-cov` after the operator confirms. Verify that 0.9.4 (or the newer version `update` selects) passes the native and prefix gates and that its overlay commit is pushed.
- [x] 3.2 Inspect the published package. Verify that the ebuild declares no `GIT_CRATES`, that 0.9.2-r1 is pruned, and that the Manifest has no `test-helper` entry.
- [x] 3.3 Have the operator run the test phase of the published version with `USE=test FEATURES=test`. Verify that it succeeds, or record each failure and its fix for 4.1.
  - Result for 0.9.4: only `dep_coverage` failed. It needs dependencies in Cargo's registry directory, and Portage vendors them. Fix: add `dep_coverage` to `CARGO_SKIP_TESTS`.

## 4. Overlay revision 0.9.4-r1

Use the version published in 3.1 if it is newer than 0.9.4.

- [x] 4.1 Rename the published ebuild to its `-r1`. Remove the guarded `test-helper` block and the `SRC_URI+=" ${CARGO_CRATE_URIS}"` line, keep the wrapper prefix step, and add any fix recorded in 3.3. Regenerate the Manifest and md5-cache. Verify that the Manifest `DIST` lines and the md5-cache `SRC_URI` are unchanged.
- [x] 4.2 Commit the revision after the operator confirms, then run `just run smoke --type all dev-util/cargo-llvm-cov`. Verify that every check passes in every native and prefix lane. If 3.3 recorded a failure, also verify that the test phase now succeeds.
- [x] 4.3 Push the overlay commit after the operator confirms. Verify that the overlay branch matches its upstream, and that `just run outdated dev-util/cargo-llvm-cov` reports no pending work for the published version.

## Workflow follow-up

- At archive, sync the deltas into the living `dev-util-cargo-llvm-cov-seed`, `cargo-crates-assets` and `smoke-checks` specs.
- Mark section 3 of the wiki handoff `package-failure-native-gate-2026-12-06-handoff.md` and the `cargo-llvm-cov` row in section 4.3 of `package-failure-prefix-smoke-handoff.md` as resolved.
- Keep DR-3 open in `package-failure-latent-overlay-defects-handoff.md`, and note there that the wrapper now prefers bundled tools and no longer stops on a missing slot.
