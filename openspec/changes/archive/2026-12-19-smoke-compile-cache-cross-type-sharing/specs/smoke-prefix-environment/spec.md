# Spec Delta

## ADDED Requirements

### Requirement: Prefix builds use the profile's compiler flags

Prefix runs SHALL build with the C and C++ optimization flags of the prefix's Gentoo profile, each given once, although the prefix bootstrap's `make.conf` appends the same flags again. This SHALL hold with and without the compile cache.

#### Scenario: C compile in a prefix run

- **WHEN** a prefix run compiles a C file with the prefix's default flags
- **THEN** the compiler command line contains `-O2 -pipe` once

#### Scenario: Run without a compile cache

- **WHEN** the operator runs `smoke --type prefix --no-compile-cache crush`
- **THEN** its C compiles use the same flags as with the compile cache

## MODIFIED Requirements

### Requirement: Prefix compile caches inside the prefix

Prefix runs SHALL use the ccache and sccache installed in the prefix image for the compile cache behavior that `smoke-compile-cache` specifies, with the package's shared Go and Rust results and the prefix's private part of `mndz-smoke-compile-cache`.

#### Scenario: C compile cached in prefix

- **WHEN** a C package is prefix-smoke-built twice with the compile cache on
- **THEN** the second build's compiles are ccache hits stored in the prefix's private part of `mndz-smoke-compile-cache`

#### Scenario: Rust results from a native run

- **WHEN** a Cargo package was native-smoke-built and is then prefix-smoke-built with the same Rust version
- **THEN** the prefix build's cacheable Rust compiles are sccache hits
