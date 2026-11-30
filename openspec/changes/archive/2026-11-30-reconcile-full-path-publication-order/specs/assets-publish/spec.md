# Spec Delta

## MODIFIED Requirements

### Requirement: Signed assets commit and push

After the unit's smoke gate has passed, as specified by `update-smoke-gate`, and after writing sidecars for a package version, the program SHALL create a GPG-signed git commit in the assets worktree that stages only those new/changed sidecar paths (including sidecars for every distfile published for that PV), with commit message `category/package: version` (version without leading `v`), then `git push` to the worktree’s configured remote. The program SHALL NOT write sidecars, commit, or push for a unit whose gate has not passed, or after publishing has halted as specified by `overlay-push`. Push failure SHALL be a hard failure for that package’s update attempt. The program SHALL NOT leave a successful package apply that depends on unpublished assets.

#### Scenario: Commit message matches overlay style

- **WHEN** assets commit is created for `dev-util/beads` at `1.0.5`
- **THEN** the commit message is exactly `dev-util/beads: 1.0.5`

#### Scenario: Push required

- **WHEN** the signed assets commit succeeds but `git push` fails
- **THEN** the unit hard-fails, the local assets commit may remain, and the prepared overlay unit is held as specified by `held-units`

#### Scenario: Multi-distfile sidecars in one commit

- **WHEN** publishing two required distfiles for the same PV (for example a deps tarball plus a companion the package still requires)
- **THEN** one assets commit stages sidecars for both basenames under that package directory with message `category/package: version`

#### Scenario: Opencode deps-only sidecars in one commit

- **WHEN** publishing `opencode-2.0.3-deps.tar.xz` for `dev-util/opencode`
- **THEN** one assets commit stages sidecars for that basename under `dev-util/opencode/` with message `dev-util/opencode: 2.0.3`
- **AND** the commit is not required to stage a models.json sidecar

#### Scenario: No sidecars before the gate

- **WHEN** a full-path unit's gate fails
- **THEN** no sidecar for its distfiles exists in the assets worktree

### Requirement: GitHub release with tarball asset

After a successful assets push, the program SHALL create a GitHub release on the assets repository via the HTTP API with:

- `tag_name` = `{pn}-{pv}`
- `name` = `{category}/{pn}-{pv}`
- `body` = `category/package: version` (same text as the assets commit message)
- `target_commitish` = the git commit that added those sidecars (not a later `main` HEAD)

The program SHALL upload one or more release assets for that tag (vendor, deps, crates, and/or companion distfiles such as models JSON). For packages that publish a single distfile, behavior SHALL match a one-element asset list. API or upload failure SHALL hard-fail the unit and trigger the publication failure hold specified by `held-units`. If the release is created and a subsequent asset upload fails, the program SHALL best-effort delete the release so a retry does not leave a partial release without all required assets.

#### Scenario: Release metadata for crush

- **WHEN** publishing version `0.77.0` of `dev-util/crush`
- **THEN** the release tag is `crush-0.77.0`, the release name is `dev-util/crush-0.77.0`, and the body is `dev-util/crush: 0.77.0`

#### Scenario: Asset filename

- **WHEN** the release is created for a Go vendor tarball alone
- **THEN** the uploaded asset name is `{pn}-{pv}-vendor.tar.xz`

#### Scenario: Multiple assets for one release

- **WHEN** publishing deps and models distfiles for the same PV under one tag
- **THEN** both files are attached to the same GitHub release tag `{pn}-{pv}`

#### Scenario: Tag points at the sidecar commit

- **WHEN** sidecars are committed and then a later assets commit lands on `main` before the GitHub release is created
- **THEN** the new tag still names the commit that added those sidecars

## ADDED Requirements

### Requirement: Assets publication failure stops unit progression

If sidecar preparation, assets commit, push, release creation, or upload fails after the gate, the unit SHALL hard-fail and be held as specified by `held-units`. It SHALL perform no later publish or verification step and create no overlay commit. Existing cleanup of a release created by the failed attempt still applies.

#### Scenario: Secondary release upload fails

- **WHEN** the crates release completes and the rusty_v8 upload fails for the same full-path unit
- **THEN** the completed release remains available and the unit is held without verifying downloads or committing to the overlay
- **AND** the failed release receives the existing best-effort cleanup
