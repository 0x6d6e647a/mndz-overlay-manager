# Spec Delta

## MODIFIED Requirements

### Requirement: Overlay dirty preflight before update mutate

After the plan phase, `update` SHALL hard-fail with status `1`, before any overlay mutation or materialize `docker build`, when `git status --porcelain` reports dirty, staged, untracked, or deleted paths in:

1. each **selected** package’s directory, unless its plan failed,
2. the directory of each package atom this run’s materialize recipe will emerge from the overlay (`dev-lang/bun-bin` when the recipe emerges `dev-lang/bun-bin::mndz`, `dev-lisp/qlot` when the recipe emerges `dev-lisp/qlot::mndz`, `dev-build/node-gyp` when the recipe emerges `dev-build/node-gyp::mndz`), even if that package is not selected, and
3. the directory of `dev-lang/bun-bin`, selected or not, when a selected Bun package needs work.

Unrelated overlay paths outside those directories SHALL NOT fail this preflight. Commands other than `update` need not run this preflight. The error SHALL name at least one dirty path or package directory and tell the operator to restore or finish that tree relative to git HEAD.

#### Scenario: Leftover bun-bin rename fails update dolt

- **WHEN** the operator runs `update dev-db/dolt`, overlay bun-bin has `bun-bin-1.3.14.ebuild` deleted and untracked `bun-bin-1.4.0.ebuild`, and ensure will emerge overlay bun-bin
- **THEN** the command exits `1` without mutating dolt and without `docker build`
- **AND** the error names `dev-lang/bun-bin` or a path under that directory

#### Scenario: Leftover qlot rename fails when recipe emerges qlot

- **WHEN** the operator runs `update` that will full-path Autolith (recipe emerges overlay qlot) and overlay qlot has `qlot-1.8.4.ebuild` deleted and untracked `qlot-1.8.5.ebuild`
- **THEN** the command exits `1` without mutating Autolith and without `docker build`
- **AND** the error names `dev-lisp/qlot` or a path under that directory

#### Scenario: Leftover node-gyp rename fails when recipe emerges node-gyp

- **WHEN** the operator runs `update` that will full-path opencode (recipe emerges overlay node-gyp) and overlay node-gyp has `node-gyp-13.0.0.ebuild` deleted and untracked `node-gyp-13.0.1.ebuild`
- **THEN** the command exits `1` without mutating opencode and without `docker build`
- **AND** the error names `dev-build/node-gyp` or a path under that directory

#### Scenario: Unrelated overlay file does not fail

- **WHEN** only `README.md` at the overlay root is dirty and selected package dirs and ensure-emerge overlay atoms are clean
- **THEN** this preflight does not fail solely because of that README

#### Scenario: Clean tree proceeds

- **WHEN** every directory that this preflight covers is clean vs HEAD
- **THEN** mutate and ensure are not blocked solely by this preflight

#### Scenario: Damaged package does not stop the others

- **WHEN** an uncommitted edit of a `dev-util/opencode` ebuild makes its planning fail, and `dev-lang/deno-bin` is clean and outdated
- **THEN** `update` commits and pushes `dev-lang/deno-bin`
- **AND** `dev-util/opencode` fails, its uncommitted edit stays as it is, and the command exits with status `1`

#### Scenario: Tool that the image keeps

- **WHEN** the run needs the image only for Autolith, the recorded image contains overlay node-gyp, and overlay node-gyp has an uncommitted edit
- **THEN** the command exits `1` without mutating Autolith, whether or not the image would have to be rebuilt
- **AND** the error names `dev-build/node-gyp` or a path under that directory

#### Scenario: Tool that the image does not contain

- **WHEN** the run needs the image only for Autolith, there is no recorded image, and overlay bun-bin has an uncommitted edit
- **THEN** this preflight does not fail

#### Scenario: Uncommitted bun-bin that nothing uses

- **WHEN** the operator runs `update dev-lang/deno-bin`, `dev-lang/deno-bin` is outdated, and overlay bun-bin has an uncommitted edit
- **THEN** `update` commits and pushes `dev-lang/deno-bin`

#### Scenario: Bun package that needs no image

- **WHEN** `dev-util/opencode` needs work, no selected package needs the image, and overlay bun-bin has an uncommitted edit
- **THEN** the command exits `1` without mutating any package
- **AND** the error names `dev-lang/bun-bin` or a path under that directory
