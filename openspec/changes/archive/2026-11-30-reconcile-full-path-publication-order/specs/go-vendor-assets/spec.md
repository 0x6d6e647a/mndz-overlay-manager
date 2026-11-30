# Spec Delta

## MODIFIED Requirements

### Requirement: Manifest SHA512 matches generated vendor hash

After a successful `ebuild … manifest` for a Go package PV unit, the program SHALL parse the package `Manifest` for the vendor distfile `{pn}-{pv}-vendor.tar.xz` and compare its SHA512 digest to the SHA512 computed for the locally built or downloaded reuse tarball. On mismatch the unit SHALL hard-fail before the gate. On match the unit SHALL continue with the order in `update-smoke-gate`. Full-path published-download verification follows `assets-publish`.

#### Scenario: Matching digests succeed

- **WHEN** Manifest SHA512 for the vendor distfile equals the locally built or downloaded reuse tarball’s SHA512
- **THEN** the unit can finish overlay preparation and enter the gate

#### Scenario: Mismatch hard-fails with assets warning

- **WHEN** Manifest SHA512 differs from the vendor tarball downloaded for reuse
- **THEN** the unit hard-fails and warns that the release already exists without a completed overlay update

#### Scenario: Local full-path mismatch stops the unit before publication

- **WHEN** Manifest SHA512 differs from the locally built tarball SHA512
- **THEN** the PV unit is a hard failure and the unit creates no new assets sidecars, commits, pushes, or releases and no overlay commit

### Requirement: Ebuild BDEPEND matches go.mod Go version

When applying overlay ebuild changes for a `DepsAndAssets` Go package on the full or reuse path, the program SHALL ensure the ebuild declares a build dependency atom `>=dev-lang/go-<version>:=` where `<version>` is the `go` directive from that package’s `go.mod` for the tag corresponding to that PV (from the temporary vendor clone on the full path, or from the go.mod probe without a vendor clone on the reuse path and for content-fix planning). The program SHALL insert such a `BDEPEND` if no `dev-lang/go` atom is present, or replace an existing `dev-lang/go` atom so it matches the required version. The program SHALL NOT remove unrelated dependency atoms. The `toolchain` directive in `go.mod`, if present, SHALL NOT be used as the BDEPEND version source.

For planning, content-fix detection, soft-skip “already matches plan,” and outdated adequacy, a local ebuild for a planned PV SHALL be treated as needing a Go BDEPEND content fix when the required `go.mod` version for that PV is known and the ebuild does **not** already contain the exact atom `>=dev-lang/go-<version>:=` (missing atom or different version). Mere presence of any `dev-lang/go` substring SHALL NOT satisfy adequacy when a required version is known. When content-fix or materialization requires BDEPEND alignment and the required `go.mod` version cannot be obtained, the program SHALL hard-fail that PV (or not soft-skip the package as fully matching) rather than silently leaving BDEPEND unchanged.

#### Scenario: Insert BDEPEND when missing

- **WHEN** the ebuild inherits `go-module` and has no `dev-lang/go` BDEPEND atom and `go.mod` requires `go 1.26.5`
- **THEN** after overlay rewrite the ebuild contains `>=dev-lang/go-1.26.5:=` in `BDEPEND`

#### Scenario: Replace outdated Go BDEPEND

- **WHEN** the ebuild has `BDEPEND=">=dev-lang/go-1.24.11:="` (or another older go atom) and `go.mod` requires `go 1.26.5`
- **THEN** after overlay rewrite the go atom is `>=dev-lang/go-1.26.5:=`

#### Scenario: Same PV missing BDEPEND is not a pure soft-skip

- **WHEN** local and remote PV are equal, assets SRC_URI is already parameterized, but the ebuild lacks the required `>=dev-lang/go-…` atom for the cloned or probed `go.mod`
- **THEN** the program does not soft-skip solely for “already at latest” or “already matches plan” and applies a content fix (including `-rN` bump when same-PV rules require it)

#### Scenario: Wrong version BDEPEND is needs-work

- **WHEN** local ebuild for planned PV has parameterized SRC_URI, correct KEYWORDS, and Manifest vendor DIST, but BDEPEND is `>=dev-lang/go-1.24.11:=` while probed `go.mod` requires `go 1.26.5`
- **THEN** the program treats that PV as needing content fix and does not soft-skip solely as already matching the plan

#### Scenario: Probe supplies go.mod for content-fix

- **WHEN** content-fix evaluation runs for a present planned PV and the go.mod probe cache (or equivalent fetch) returns `go 1.26.5` for that PV’s tag
- **THEN** adequacy of BDEPEND is judged against `1.26.5` without requiring a vendor clone solely for the content-fix decision

### Requirement: Overlay commit after each successful Go PV unit

After a `DepsAndAssets` Go planned PV completes every step required before signing by `update-smoke-gate`, the program SHALL create the signed overlay commit for that unit before materializing the next planned PV for the same package. The commit SHALL use message `category/package: version` with the written ebuild version string (without leading `v`). The program SHALL NOT leave that unit’s paths uncommitted solely to batch multiple PVs into a later barrier.

#### Scenario: Sequential PVs each committed before next

- **WHEN** two distinct planned PVs need materialization and both succeed
- **THEN** the first PV’s overlay commit exists in HEAD before the second PV’s dirty check and mutation begin

### Requirement: Preserve Go donor build and local patch contracts

Go apply SHALL preserve donor-owned compile, test, install, completion, and optional-dependency behavior when updating assets URLs, Go BDEPEND, KEYWORDS, or the ebuild filename. Apply SHALL preserve explicit `FILESDIR` and `PATCHES` references and their package-local files. It SHALL NOT automatically rebase, rename, remove, or replace a local patch to make an update succeed. A later failed verification SHALL NOT produce a successful package result or signed overlay success commit; existing late-failure diagnostics and temporary-workspace retention SHALL apply.

#### Scenario: Caddy analyzer donor survives a PV bump

- **WHEN** Go apply updates caddy-analyzer using a donor with an explicit `caddy-analyzer-0.7.4-offline-geoip.patch` reference
- **THEN** the new ebuild preserves that reference, `CGO_ENABLED=0`, version injection, `dobin caddy-analyze`, completion generation, test gating, temporary test configuration, and firewall dependency notices
- **AND** only the update-owned fields change

#### Scenario: Verification failure does not become a success commit

- **WHEN** a caddy-analyzer update fails Manifest or asset-digest verification
- **THEN** the unit hard-fails without a successful signed overlay commit or success line
- **AND** a full-path local Manifest failure produces zero publication effects, while a failure verifying the published download follows the verification hold in `held-units`

## ADDED Requirements

### Requirement: Go overlay preparation

For full and reuse paths, the program SHALL use the `${PV}` assets URL and generate the Manifest from the package directory in the order specified by `update-smoke-gate`. It SHALL write the ebuild at the new PV, or for a same-PV content or Manifest fix increment the highest local non-live revision for that PV. An unrevised ebuild ranks below `-r1` and numbered revisions rank numerically. Asset and release identity SHALL use PV without revision.

#### Scenario: Version bump filename

- **WHEN** local newest is `crush-0.76.0.ebuild` and remote PV is `0.77.0`
- **THEN** the overlay ebuild path becomes `crush-0.77.0.ebuild` with assets SRC_URI using `${PV}`

#### Scenario: Same PV SRC_URI fix bumps revision

- **WHEN** local newest is `dolt-2.1.6.ebuild` with a frozen non-`${PV}` assets URL and remote PV is still `2.1.6`
- **THEN** the program produces `dolt-2.1.6-r1.ebuild` with parameterized assets SRC_URI

#### Scenario: Same PV fix advances past existing revision

- **WHEN** local has `dolt-2.1.6-r1.ebuild` (and planned remote PV is still `2.1.6`) and a content or Manifest fix is required
- **THEN** the program produces `dolt-2.1.6-r2.ebuild` (not an overwrite-only write of `-r1` as if bare were the base)

## REMOVED Requirements

### Requirement: Assets publish before overlay mutation

**Reason**: The gate must test the prepared overlay before assets publication.
**Migration**: Follow the sequence in `update-smoke-gate` and failure handling in `held-units`.

### Requirement: Overlay apply after assets publish

**Reason**: Overlay preparation precedes the gate.
**Migration**: Apply the Go overlay preparation requirement and sign the unit commit in the order specified by `update-smoke-gate`.

### Requirement: Orphan assets warning on late overlay failure

**Reason**: The full path completes local overlay preparation before publication.
**Migration**: Use `assets-publish` and `held-units` for publication and published-download verification failures. Reuse failures may still report that the release already exists.
