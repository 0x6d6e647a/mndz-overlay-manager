# Spec Delta

## ADDED Requirements

### Requirement: Vendor repository files a git package builds from

A vendored `harfbuzz-subset-sys` package SHALL keep its path within its repository, and the crates tarball SHALL also contain that repository's `src/` directory and `COPYING` file from the locked commit, at their repository paths under `cargo_home/git/<repo>-<commit8>/`. Upstream's package files SHALL stay unchanged.

#### Scenario: HarfBuzz subsetter sources are present

- **WHEN** full-path materialize runs for a wordcraft version whose lock records `harfbuzz-subset-sys` at harfbuzz commit `f32ed1e5…`
- **THEN** the crates tarball contains `cargo_home/git/harfbuzz-f32ed1e5/rust/harfbuzz-subset-sys/Cargo.toml`
- **AND** it contains `cargo_home/git/harfbuzz-f32ed1e5/src/harfbuzz-subset.cc` and `cargo_home/git/harfbuzz-f32ed1e5/COPYING`

#### Scenario: Offline build compiles the subsetter

- **WHEN** that wordcraft version is built from its crates tarball with no network
- **THEN** `harfbuzz-subset-sys` compiles `../../src/harfbuzz-subset.cc` from the tarball

#### Scenario: Other sources keep the flat layout

- **WHEN** the same lock also records craft-libs packages
- **THEN** each craft-libs package is directly under its `cargo_home/git/craft-libs-<commit8>/` directory

### Requirement: Fail when the repository layout changes

When the locked commit lacks the expected `harfbuzz-subset-sys` package path, `src/` directory or `COPYING` file, the unit SHALL hard-fail before Manifest, smoke, or publication. The message SHALL begin with `cargo git vendor failed:` and SHALL name the git source and the missing path.

#### Scenario: Upstream moves the package

- **WHEN** a lock records `harfbuzz-subset-sys` at a commit that has no `rust/harfbuzz-subset-sys/`
- **THEN** the unit fails with a message naming the harfbuzz source and `rust/harfbuzz-subset-sys`
- **AND** no smoke container starts for that unit

### Requirement: Reject a build script path the tarball lacks

When the build script of a vendored git package contains a string literal that begins with `../`, and that path does not exist relative to the package's vendored directory, the unit SHALL hard-fail before Manifest, smoke, or publication. The message SHALL begin with `cargo git vendor failed:` and SHALL name the package, its git source and the path. Comments SHALL NOT be checked.

#### Scenario: Unlisted package reads outside itself

- **WHEN** a vendored git package other than `harfbuzz-subset-sys` has a build script containing `.file("../../include/api.c")`, and the tarball has no such file
- **THEN** the unit fails with a message naming that package, its git source and `../../include/api.c`
- **AND** no smoke container starts for that unit

#### Scenario: Listed package passes

- **WHEN** `harfbuzz-subset-sys` is vendored with its repository's `src/`
- **THEN** its `../../src/harfbuzz-subset.cc` literal does not fail the unit

#### Scenario: Comment is ignored

- **WHEN** a build script mentions `"../../src"` only in a comment
- **THEN** the unit does not fail for that path

## MODIFIED Requirements

### Requirement: Git source fragment

A crates tarball with vendored git packages SHALL contain `cargo_home/git/sources.toml`. It SHALL hold one Cargo `[source]` replacement per locked git source: the original `git` URL with the same reference kind (`rev`, `branch`, or `tag`) and reference text as the lock, replaced by a `directory` source at `@ECARGO_HOME@/git/<repo>-<commit8>`, or at the package's parent directory below it when the package keeps its repository path.

#### Scenario: One replacement per revision

- **WHEN** cadcraft 0.20.1's lock records git sources at 5 distinct revisions
- **THEN** `cargo_home/git/sources.toml` declares 5 replaced git sources, each with its `rev` and a `directory` under `@ECARGO_HOME@/git/`

#### Scenario: Branch reference

- **WHEN** a lock source reads `git+https://example.org/x?branch=main#<commit>`
- **THEN** its replacement declares `branch = "main"`, not `rev`

#### Scenario: Package that keeps its repository path

- **WHEN** a lock records `harfbuzz-subset-sys` at harfbuzz commit `f32ed1e5…`
- **THEN** that source's replacement declares `directory = "@ECARGO_HOME@/git/harfbuzz-f32ed1e5/rust"`
