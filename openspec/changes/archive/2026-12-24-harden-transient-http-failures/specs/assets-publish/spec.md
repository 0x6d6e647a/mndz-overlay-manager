# Spec Delta

## ADDED Requirements

### Requirement: The reply to an upload may take five minutes

After sending a release asset, the program SHALL wait up to 5 minutes for GitHub's reply. The time spent sending the asset SHALL NOT count toward that limit.

#### Scenario: GitHub needs longer than 30 seconds

- **WHEN** a 377 MB asset has been sent and GitHub replies with success after 90 seconds
- **THEN** the upload succeeds

### Requirement: A failed upload is checked before cleanup

When an asset upload fails, the program SHALL ask GitHub which assets the release holds. When the asset is listed there as fully uploaded, with the same name, size and SHA-256 digest as the local file, the program SHALL treat the upload as successful. When the digest is missing or this check fails, the asset SHALL count as not uploaded.

#### Scenario: Only the reply was lost

- **WHEN** an upload gets no reply and the release lists the asset as uploaded with the local file's size and SHA-256
- **THEN** the release is kept and publishing continues

#### Scenario: The asset is incomplete

- **WHEN** an upload fails and the release lists the asset as not fully uploaded
- **THEN** the program does not treat the upload as successful

### Requirement: A failed upload is repeated once

When an upload failed because of a 5xx response, a missing reply or a broken connection, and the check does not find the asset, the program SHALL remove any incomplete asset of that name from the release and upload the file one more time. The second upload SHALL be checked in the same way. An upload that GitHub refused with a 4xx response SHALL NOT be repeated.

#### Scenario: The second upload succeeds

- **WHEN** the first upload fails with HTTP 502, the asset is not on the release, and the second upload succeeds
- **THEN** the unit continues as if the first upload had succeeded

#### Scenario: The second upload fails too

- **WHEN** both uploads fail and neither check finds the asset
- **THEN** the program cleans up the release and holds the unit
- **AND** it makes no third upload

#### Scenario: The upload is refused

- **WHEN** an upload fails with HTTP 422
- **THEN** the program does not upload the file again

### Requirement: A lost reply to release creation is recovered

When creating a release fails because of a 5xx response, a missing reply or a broken connection, the program SHALL look up the release by its tag. When a release exists with the requested tag and name and without assets, the program SHALL use it and upload the assets. Otherwise the creation SHALL count as failed. The program SHALL NOT send the creation request again.

#### Scenario: The release exists

- **WHEN** the creation request gets no reply and the lookup finds an empty release with the requested tag and name
- **THEN** the program uploads the assets to that release

#### Scenario: The release does not exist

- **WHEN** the creation request gets HTTP 502 and the lookup finds no release for the tag
- **THEN** the unit fails at release creation and is held

#### Scenario: The release already has assets

- **WHEN** the lookup finds a release for the tag that already holds an asset
- **THEN** the program does not change that release and the unit fails

### Requirement: Cleanup removes the attempt's tag

After it has deleted a release because of a failed upload, the program SHALL also delete the release's git tag when the tag did not exist before this attempt. It SHALL keep a tag that existed before. When the deletion of the release is not confirmed, it SHALL NOT delete the tag.

#### Scenario: The attempt created the tag

- **WHEN** creating release `dolt-2.9.1` created its tag and the upload then fails for good
- **THEN** both the release and the tag are deleted

#### Scenario: The tag existed before

- **WHEN** the tag existed before the attempt and named the sidecar commit
- **THEN** cleanup deletes the release and keeps the tag

### Requirement: A leftover tag must name the sidecar commit

A git tag without a release SHALL NOT block full publication at classification. Before creating a release, the program SHALL check whether its git tag exists. When the tag names the sidecar commit, the program SHALL use it. When it names anything else, the program SHALL fail the unit without creating a release or changing the tag. The error SHALL give the assets repository, the tag, both commits, and that the operator must delete the tag before retrying.

#### Scenario: The leftover tag is right

- **WHEN** tag `dolt-2.9.1` has no release and names the commit that holds the sidecars being published
- **THEN** the program creates the release on that tag

#### Scenario: The leftover tag is wrong

- **WHEN** tag `filmcraft-0.17.1` has no release and names another commit than the sidecar commit
- **THEN** no release is created, the tag is unchanged, and the held unit's error names the tag and both commits

#### Scenario: The tag check fails

- **WHEN** GitHub does not answer whether the tag exists
- **THEN** the unit fails before a release is created

## MODIFIED Requirements

### Requirement: Signed assets commit and push

After the unit's smoke gate has passed, as specified by `update-smoke-gate`, and after writing sidecars for a package version, the program SHALL create a GPG-signed git commit in the assets worktree that stages only those new/changed sidecar paths (including sidecars for every distfile published for that PV), with commit message `category/package: version` (version without leading `v`), then `git push` to the worktree’s configured remote. When every sidecar is identical to its committed copy, the program SHALL NOT create a commit and SHALL use the commit that last changed those sidecars as the sidecar commit. The program SHALL NOT write sidecars, commit, or push for a unit whose gate has not passed, or after publishing has halted as specified by `overlay-push`. Push failure SHALL be a hard failure for that package’s update attempt. The program SHALL NOT leave a successful package apply that depends on unpublished assets.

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

#### Scenario: Checksums are already committed

- **WHEN** an earlier run committed and pushed the sidecars for `dolt-2.9.1` but its upload failed, and a rerun builds an identical tarball
- **THEN** no new assets commit is created
- **AND** the release for `dolt-2.9.1` names the earlier commit

#### Scenario: The rebuilt tarball differs

- **WHEN** a rerun builds a tarball whose checksums differ from the committed ones
- **THEN** the changed sidecars are committed and pushed, and that commit is the sidecar commit

### Requirement: GitHub release with tarball asset

After a successful assets push, the program SHALL create a GitHub release on the assets repository via the HTTP API with:

- `tag_name` = `{pn}-{pv}`
- `name` = `{category}/{pn}-{pv}`
- `body` = `category/package: version` (same text as the assets commit message)
- `target_commitish` = the git commit that added those sidecars (not a later `main` HEAD)

In these fields, the version includes the assets revision when the ebuild has one, as specified by `deps-assets`.

The program SHALL upload one or more release assets for that tag (vendor, deps, crates, and/or companion distfiles such as models JSON). For packages that publish a single distfile, behavior SHALL match a one-element asset list. A release creation or upload failure that the program cannot recover from SHALL hard-fail the unit and trigger the publication failure hold specified by `held-units`. If the release is created and a subsequent asset upload fails, the program SHALL best-effort delete the release, and the git tag when this attempt created it, so a retry does not leave a partial release without all required assets.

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

#### Scenario: Release metadata with an assets revision

- **WHEN** publishing `dev-util/opencode` 2.6.7 with assets revision `-r1`
- **THEN** the release tag is `opencode-2.6.7-r1`, the release name is `dev-util/opencode-2.6.7-r1`, and the body is `dev-util/opencode: 2.6.7-r1`
