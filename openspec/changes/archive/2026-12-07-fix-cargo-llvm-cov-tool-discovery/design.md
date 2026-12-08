# Design

## Context

See [the proposal](proposal.md) for the failures. These facts shape the approach:

- `update` writes a new PV from the highest non-live ebuild in the overlay, so a fix to the current ebuild carries into 0.9.4. `overlay-test-use` requires a new `-rN` for a content-only edit.
- 0.9.2 takes `test-helper` from git and 0.9.4 takes `taiki-e-test-helper` from crates.io. The template has to build both.
- `test-helper` is a dev-dependency, and the smoke gates do not enable tests. Neither gate compiles it.
- Upstream looks for tools in this order: `LLVM_COV`/`LLVM_PROFDATA`, the selected compiler's host tools directory, a rustup install prompt, and (since 0.9.3) `PATH`. The `PATH` step needs an exact version match. Gentoo pairs, for example, rustc on LLVM 23.1.1 with LLVM 23.1.6, so the wrapper's slot lookup is still needed.
- Gentoo's `rust-bin` bundles no `llvm-cov`. A rustup toolchain does when its LLVM tools component is installed.

Planning spikes ran a prototype wrapper with unmodified 0.9.2 and 0.9.4 on a conventional Gentoo host. It selected the right tools for rustup and for Gentoo Rust. Without tools, coverage failed with upstream's error and `--version` worked. The prefix paths and the upstream test suite have not been exercised.

## Goals / Non-Goals

**Goals:**

- One ebuild body that builds both 0.9.2 and 0.9.4.
- One lookup, shared by the installed wrapper and `src_test`.
- Leave every choice upstream already makes correctly to upstream.

**Non-Goals:**

- Reading Cargo configuration files from the wrapper.
- Preventing a Gentoo Rust and LLVM slot mismatch at install time.

## Decisions

### Guard the `test-helper` rewrite, then remove it

`0.9.2-r1` wraps the existing rewrite in `if [[ -v GIT_CRATES[test-helper] ]]`. The strict checks inside the block stay. The condition is false when the array is undeclared, which is the generated 0.9.4 form.

`0.9.4-r1` then deletes the block and the empty `SRC_URI+=" ${CARGO_CRATE_URIS}"` line by hand. Alternatives were to keep the unused block permanently, or to have the manager remove it. The second puts package-specific shell editing in Haskell.

### Keep the wrapper and narrow what it does

The lookup in `files/cargo-llvm-cov` becomes:

```
both LLVM variables set            --> change nothing
compiler bundles both tools        --> change nothing, upstream finds them
matching Gentoo slot has the tools --> set the unset variables
otherwise                          --> change nothing, upstream decides
```

The wrapper then always starts the real binary. It finds the bundled tools next to the directory printed by `--print target-libdir`, which is the directory upstream checks. The compiler is `RUSTC`, then `CARGO_BUILD_RUSTC`, then `rustc` on `PATH`. A rustup proxy on `PATH` resolves `cargo +toolchain` and `rust-toolchain.toml` itself.

The alternative was to remove the wrapper and patch the slot lookup into upstream's `src/context.rs`, as the user report proposes. That also follows a `rustc` from a Cargo configuration file. It was rejected because upstream edits to that code can break the patch and hold an automatic update. The report's patch already shows this: on 0.9.4, part of it applied with fuzz to the wrong error branch.

Correcting only the paths was rejected because the reported rustup setup would still fail.

### Defer to upstream when no tools are found

The wrapper currently stops with an error, which also breaks `--version`, `--help` and the rustup install prompt. Upstream knows which commands need the tools. A note naming the missing Gentoo slot was considered and left out, because from the wrapper it would also appear for commands that need no tools.

### Adjust the prefix once, in `src_prepare`

The ebuild inherits `prefix`, copies the wrapper from `FILESDIR` to `${T}`, and runs `hprefixify` on the copy. `src_install` installs that copy and `src_test` sources it. `hprefixify` does nothing outside a prefix. A dry run of its substitution on the current wrapper corrected the interpreter, both LLVM paths and the `exec` path. The revised wrapper must keep those paths in forms it matches.

This step is outside the `GIT_CRATES` guard, so it stays when `0.9.4-r1` removes the guarded block.

### Simulate a compiler with bundled tools in smoke

The smoke images only have Gentoo's Rust. The new `bundled-tools` check creates, in its own directory:

- a `rustc` script that answers exactly `--print target-libdir` with a directory of its own, and passes every other call to the real `rustc`;
- `llvm-cov` and `llvm-profdata` scripts beside that directory, which each leave a marker file and then run the real tool from the matching slot under `${EPREFIX}/usr/lib/llvm`.

It runs `cargo llvm-cov` on a new library with `RUSTC` naming the script and both LLVM variables unset, then requires both markers. The markers matter because the Gentoo slot is installed too, so the old wrapper produces a successful report with the wrong tools. The spike confirmed that the old lookup picks the slot and the new one uses the simulated tools.

Parsing verbose output was rejected because it depends on upstream's log format. Installing rustup in the smoke images was rejected because it adds network use and a second toolchain. A one-time check on the operator's host covers real rustup.

### Run the test phase outside the gate

The operator runs the test phase for `0.9.2-r1` before it is pushed, and for 0.9.4 after `update` publishes it. A test failure in 0.9.4 is fixed in `0.9.4-r1`, which is needed anyway.

The 0.9.4 test phase failed in one new test, `dep_coverage`. `--dep-coverage` only recognizes dependencies under Cargo's `registry/src/index.crates.io-*` directory, and the default report filter ignores every vendored source directory. Portage vendors all crates, so the test cannot pass in the ebuild, and `0.9.4-r1` skips it.

## Risks / Trade-offs

- **A `rustc` set only in a Cargo configuration file can get tools for a different compiler** → This limitation exists today. Setting `RUSTC`, or both LLVM variables, avoids it, and 0.9.3 and later warn when the versions are not known to be compatible.
- **Gentoo Rust and LLVM slots can still diverge** → Coverage fails with upstream's error and the gate holds the package. The version check no longer fails with it. The separate handoff tracks the dependency.
- **Upstream's error does not name the Gentoo slot to install** → Accepted in exchange for working `--version`, `--help` and rustup setup.
- **Upstream returns to a git `test-helper` after `0.9.4-r1`** → The offline build fails at the gate, and the rewrite has to be restored.
- **0.9.4's new tests may fail offline** → They are only found after 0.9.4 is published. Tests are off by default, and `0.9.4-r1` carries the fix.
- **A newer version may be released before `update` runs** → `update` picks the version and the gate tests it. The follow-up revision then applies to that version.

## Migration Plan

1. Land the manager changes with `just check` green.
2. Commit `0.9.2-r1` in the overlay, then run both smoke types, the test phase and the host check.
3. Push it after the operator confirms.
4. Run `update` for the package after the operator confirms, then run the 0.9.4 test phase.
5. Commit, smoke and push `0.9.4-r1`.

If 0.9.4 fails its gate, the unit is held and `0.9.2-r1` stays current. If a published revision is faulty, publish a further revision instead of restoring an earlier file.
