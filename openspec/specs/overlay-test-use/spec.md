# overlay-test-use Specification

## Purpose

Portage `IUSE=test` + `RESTRICT="!test? ( test )"` convention for non-prebuilt mndz-overlay packages, `src_test` expectations, and mandatory `-rN` revision policy for non-version ebuild content edits. This is overlay product truth, not mndz-overlay-manager runtime behavior.

## Requirements

### Requirement: Overlay test USE and RESTRICT convention

Every non-prebuilt mndz-overlay package that exposes a Portage test phase SHALL declare `test` in `IUSE` and SHALL set `RESTRICT` to include `!test? ( test )` (merged with any other RESTRICT tokens) so Portage skips the test phase when `USE=-test` even if `FEATURES` includes `test`.

Prebuilt packages (`dev-lang/bun-bin`, `dev-lang/deno-bin`, `dev-util/grok-build-bin`, `dev-util/grok-bot-bin`, `net-analyzer/witen-warden-bin`, `dev-util/kiro-cli-bin`, `dev-util/kiro-ide-bin`, `dev-util/claude-code-bin`, `dev-util/claude-desktop-bin`) are exempt from this requirement.

#### Scenario: Compliant package has both tokens

- **WHEN** a non-prebuilt package ebuild that defines or inherits a non-empty test phase is inspected
- **THEN** its `IUSE` includes `test`
- **AND** its `RESTRICT` includes the conditional token list `!test? ( test )`

#### Scenario: badger remains the reference shape

- **WHEN** `dev-db/badger` is inspected
- **THEN** it satisfies the convention (`IUSE` includes `test`, `RESTRICT` includes `!test? ( test )`, and `src_test` runs Go tests)
- **AND** a content-only revbump is not required solely to restate that compliance

#### Scenario: Grok Bot is prebuilt

- **WHEN** `dev-util/grok-bot-bin` is inspected
- **THEN** it is exempt from the `IUSE=test` convention
- **AND** its `IUSE` does not include `test`

#### Scenario: Warden is prebuilt

- **WHEN** `net-analyzer/witen-warden-bin` is inspected
- **THEN** it is exempt from the `IUSE=test` convention
- **AND** its `IUSE` does not include `test`

#### Scenario: Kiro CLI is prebuilt

- **WHEN** `dev-util/kiro-cli-bin` is inspected
- **THEN** it is exempt from the `IUSE=test` convention
- **AND** its `IUSE` does not include `test`

#### Scenario: Kiro IDE is prebuilt

- **WHEN** `dev-util/kiro-ide-bin` is inspected
- **THEN** it is exempt from the `IUSE=test` convention
- **AND** its `IUSE` does not include `test`

#### Scenario: Claude Code is prebuilt

- **WHEN** `dev-util/claude-code-bin` is inspected
- **THEN** it is exempt from the `IUSE=test` convention
- **AND** its `IUSE` does not include `test`

#### Scenario: Claude Desktop is prebuilt

- **WHEN** `dev-util/claude-desktop-bin` is inspected
- **THEN** it is exempt from the `IUSE=test` convention
- **AND** its `IUSE` does not include `test`

#### Scenario: Key package inherits the convention

- **WHEN** `sec-keys/openpgp-keys-anthropic-claude-code` is inspected
- **THEN** its `IUSE` includes `test` and its `RESTRICT` includes `!test? ( test )`, both from the `sec-keys` eclass

### Requirement: Mandatory revision bump for non-version ebuild content edits

When mndz-overlay ebuild content changes without changing the upstream package version (`PV`), the change SHALL be published as a new Portage revision (`-rN`): the live ebuild filename SHALL be `${PN}-${PV}-rN.ebuild` with N greater than any previous revision for that PV (or `-r1` if the previous live file was unrevised `${PN}-${PV}.ebuild`). In-place content edits that leave the same live ebuild path as the final result without a revision increase SHALL NOT be used for such fixes.

#### Scenario: Content-only fix increases revision

- **WHEN** an ebuild is modified only for IUSE, RESTRICT, `src_test`, or other non-PV content
- **THEN** the published ebuild path uses the next `-rN` for that PV
- **AND** Manifest and package md5-cache entries match the new revision

#### Scenario: Unrevised file becomes -r1

- **WHEN** the previous live ebuild was `category/package/package-1.2.3.ebuild` with no revision suffix
- **THEN** the content fix is published as `category/package/package-1.2.3-r1.ebuild` (not an overwrite of `package-1.2.3.ebuild` as the sole live file without revbump)

### Requirement: ralph-tui test USE gate

The mndz-overlay package `dev-util/ralph-tui` SHALL declare `IUSE` including `test` and SHALL set `RESTRICT` including `!test? ( test )`. `src_test` SHALL invoke the package test command (`bun test`) when the test phase runs. Content-only fixes that introduce or adjust these tokens SHALL ship as a revision bump of the current PV.

#### Scenario: RESTRICT present after revbump

- **WHEN** the live ralph-tui ebuild is inspected
- **THEN** it is a `-rN` ebuild for the prior PV (or higher N if already revised) when the gate was introduced as content-only
- **AND** it contains `RESTRICT` including `!test? ( test )`
- **AND** it still offers `test` in `IUSE`

#### Scenario: src_test runs bun test when enabled

- **WHEN** `USE=test` and `FEATURES=test` allow the test phase for ralph-tui
- **THEN** `src_test` invokes `bun test` (or equivalent failure-checked bun test entrypoint)

### Requirement: Go packages with existing suites are USE-gated

`dev-db/dolt`, `dev-util/beads`, `dev-util/crush`, `dev-util/gastown`, and `net-analyzer/caddy-analyzer` SHALL each declare `IUSE` including `test`, set `RESTRICT` including `!test? ( test )`, retain a `src_test` that runs the package Go tests (`ego test` or equivalent), and publish content-only gate fixes as revision bumps. For `dev-util/gastown`, `src_test` SHALL run the Go tests in short mode.

#### Scenario: dolt gated

- **WHEN** the live dolt ebuild is inspected
- **THEN** it includes `test` in `IUSE` and `!test? ( test )` in `RESTRICT`
- **AND** `src_test` still runs Go tests
- **AND** the ebuild filename reflects a revision bump when the gate was introduced as content-only relative to an unrevised prior live file

#### Scenario: beads and crush gated

- **WHEN** the live beads and crush ebuilds are inspected
- **THEN** each satisfies the same IUSE, RESTRICT, `src_test`, and revision rules as dolt

#### Scenario: gastown gated

- **WHEN** the live gastown ebuild is inspected
- **THEN** it includes `test` in `IUSE` and `!test? ( test )` in `RESTRICT`
- **AND** `src_test` runs the Go tests in short mode
- **AND** an initial ebuild that already contains the gate is compliant without a revision bump solely for that gate

#### Scenario: Caddy analyzer runs its suite without external downloads

- **WHEN** `USE=test` and `FEATURES=test` enable caddy-analyzer's test phase
- **THEN** `src_test` runs `ego test ./...` with configuration isolated beneath the Portage temporary directory
- **AND** the interval filtering test does not download GeoIP databases
- **AND** the missing-GeoIP regression test passes and HTTP contract tests use loopback fixtures
- **AND** upstream test failures fail the test phase

### Requirement: Cargo packages gate inherited cargo_src_test

`dev-util/hk`, `dev-util/mise`, and `dev-util/usage` SHALL each declare `IUSE` including `test` and set `RESTRICT` including `!test? ( test )` so the cargo.eclass-exported test phase is skipped when `USE=-test`. When `USE=test` and `FEATURES=test` allow the phase, tests SHALL run via `cargo_src_test` (default eclass export or an explicit wrapper that invokes it). Content-only gate fixes SHALL ship as revision bumps. Optional `CARGO_SKIP_TESTS` or documented skips MAY be used for known-broken offline cases without removing the USE gate.

#### Scenario: mise RESTRICT gates cargo tests

- **WHEN** the live mise ebuild is inspected
- **THEN** `IUSE` includes `test` and `RESTRICT` includes `!test? ( test )`
- **AND** the ebuild is a `-rN` revision when the gate was content-only relative to an unrevised prior live file
- **AND** no override disables the cargo test phase when USE and FEATURES allow tests (other than documented skips)

#### Scenario: hk and usage match mise

- **WHEN** the live hk and usage ebuilds are inspected
- **THEN** each satisfies the same IUSE, RESTRICT, cargo test, and revision rules as mise

### Requirement: opencode and openspec gain gated src_test

`dev-util/opencode` and `dev-util/openspec` SHALL each declare `IUSE` including `test`, set `RESTRICT` including `!test? ( test )` (opencode SHALL retain its existing `strip` restriction by merging tokens), define `src_test` that runs an upstream test command using the package’s deps layout, and publish content-only gate fixes as revision bumps.

For `dev-util/opencode`, `src_test` SHALL `cd` to `packages/cli` and SHALL invoke `bun-<exact> test --timeout 30000 --only-failures` (or an equivalent failure-checked bun test entrypoint using the compile-pin bun-bin). The ebuild SHALL NOT skip, `|| true`, or otherwise ignore test failures. Known failing cases (ACP subprocess JSON-RPC parse; standalone pid-namespace kill) MAY remain failing until a later change; they SHALL NOT be filtered out solely to make `FEATURES=test` green.

#### Scenario: opencode merges strip and test RESTRICT

- **WHEN** the live opencode ebuild is inspected
- **THEN** `RESTRICT` includes both `strip` and `!test? ( test )`
- **AND** `IUSE` includes `test`
- **AND** `src_test` is defined and invokes `bun-<exact> test` from `packages/cli` when the test phase runs
- **AND** the ebuild is a `-rN` revision when the gate or v2 retarget was content-only relative to an unrevised prior live file

#### Scenario: opencode src_test does not skip failures

- **WHEN** `USE=test` and `FEATURES=test` run `src_test` for opencode and the bun test suite reports failures
- **THEN** the test phase fails (non-zero / `die`)
- **AND** the ebuild does not exclude `*.subprocess.test.ts` solely to hide those failures

#### Scenario: openspec has gated npm-oriented tests

- **WHEN** the live openspec ebuild is inspected
- **THEN** `IUSE` includes `test` and `RESTRICT` includes `!test? ( test )`
- **AND** `src_test` is defined and invokes an offline-appropriate test entrypoint when the test phase runs
- **AND** the ebuild is a `-rN` revision when the gate was content-only relative to an unrevised prior live file

### Requirement: photocraft gates workspace cargo tests

`media-gfx/photocraft` SHALL declare `IUSE` including `test` and set `RESTRICT` including `!test? ( test )`. When the test phase runs, `src_test` SHALL run the Cargo workspace tests excluding `photocraft-web` and `xtask`. That phase SHALL NOT receive a package selection that limits it to the GUI or CLI package. Content-only gate fixes SHALL ship as revision bumps.

#### Scenario: test USE is present

- **WHEN** the live photocraft ebuild is inspected
- **THEN** `IUSE` includes `test` and `RESTRICT` includes `!test? ( test )`

#### Scenario: Workspace tests are not narrowed to one binary

- **WHEN** `USE=test` and `FEATURES=test` run `src_test`
- **THEN** the phase runs workspace tests excluding `photocraft-web` and `xtask`
- **AND** the phase does not pass a package selection that omits the library crates

### Requirement: Storytold craft apps gate workspace cargo tests

Each Storytold craft app SHALL declare `IUSE` including `test` and set `RESTRICT` including `!test? ( test )`. When the test phase runs, `src_test` SHALL run the Cargo workspace tests excluding `<name>-web` and `xtask`. That phase SHALL NOT receive a package selection that limits it to the GUI or CLI package.

#### Scenario: test USE is present

- **WHEN** a live Storytold craft app ebuild is inspected
- **THEN** `IUSE` includes `test` and `RESTRICT` includes `!test? ( test )`

#### Scenario: Workspace tests are not narrowed to one binary

- **WHEN** `USE=test` and `FEATURES=test` run `src_test` for a Storytold craft app
- **THEN** the phase runs workspace tests excluding `<name>-web` and `xtask`
- **AND** the phase does not pass a package selection that omits the library crates
