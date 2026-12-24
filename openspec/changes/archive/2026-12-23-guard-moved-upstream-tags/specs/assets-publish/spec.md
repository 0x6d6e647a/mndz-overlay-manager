# Spec Delta

## MODIFIED Requirements

### Requirement: GitHub release with tarball asset

After a successful assets push, the program SHALL create a GitHub release on the assets repository via the HTTP API with:

- `tag_name` = `{pn}-{pv}`
- `name` = `{category}/{pn}-{pv}`
- `body` = `category/package: version` (same text as the assets commit message)
- `target_commitish` = the git commit that added those sidecars (not a later `main` HEAD)

In these fields, the version includes the assets revision when the ebuild has one, as specified by `deps-assets`.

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

#### Scenario: Release metadata with an assets revision

- **WHEN** publishing `dev-util/opencode` 2.6.7 with assets revision `-r1`
- **THEN** the release tag is `opencode-2.6.7-r1`, the release name is `dev-util/opencode-2.6.7-r1`, and the body is `dev-util/opencode: 2.6.7-r1`

### Requirement: Multi-asset reuse requires all basenames

When materializing a PV via reuse of an existing assets release, the program SHALL treat reuse as successful only when the release tag `{pn}-{pv}` exists and **every** required asset basename for that package/PV is present and downloadable. If the tag is missing, or any required basename is missing, the program SHALL treat the outcome as not-found for reuse and take the full materialize path (or hard-fail if full path is not applicable). Partial presence of a subset of required assets SHALL NOT count as successful reuse. Extra unrequired assets on the tag (for example an unused models.json) SHALL NOT cause reuse to fail. In these names, `{pv}` includes the assets revision when the ebuild has one, as specified by `deps-assets`.

#### Scenario: Both deps and models present

- **WHEN** release `opencode-2.0.3` has assets `opencode-2.0.3-deps.tar.xz` and `opencode-2.0.3-models.json`
- **THEN** reuse for opencode at that PV succeeds
- **AND** the required download is the deps tarball (models.json is extra/unrequired)

#### Scenario: Deps without models is reusable

- **WHEN** release `opencode-2.0.3` has only `opencode-2.0.3-deps.tar.xz`
- **THEN** reuse for opencode at that PV succeeds (models.json is not a required basename)

#### Scenario: Opencode deps-only reuse

- **WHEN** release `opencode-2.0.3` has asset `opencode-2.0.3-deps.tar.xz`
- **THEN** reuse for opencode at that PV downloads that file
- **AND** a models.json asset is not required

#### Scenario: Extra unused models.json does not block reuse

- **WHEN** release `opencode-2.0.3` has `opencode-2.0.3-deps.tar.xz` and also `opencode-2.0.3-models.json`
- **THEN** reuse for opencode at that PV succeeds using the deps asset

#### Scenario: Reuse with an assets revision

- **WHEN** the ebuild has assets revision `-r1` and releases `opencode-2.6.7` and `opencode-2.6.7-r1` both exist
- **THEN** reuse looks up only `opencode-2.6.7-r1`

### Requirement: Deps distfile release assets

When publishing an npm or Bun dependency tarball, the GitHub release asset filename SHALL be `{pn}-{pv}-deps.tar.xz` (overlay package name and PV without the ebuild revision). Checksum sidecars, assets-repo layout paths, release tag `{pn}-{pv}`, and commit message `category/package: version` SHALL use the same rules as vendor distfiles. Core publish helpers SHALL accept the deps basename without assuming a `-vendor` suffix. In these names, `{pv}` includes the assets revision when the ebuild has one, as specified by `deps-assets`.

#### Scenario: openspec release asset name

- **WHEN** publishing version `1.4.2` of package name `openspec`
- **THEN** the uploaded release asset name is `openspec-1.4.2-deps.tar.xz` and the release tag is `openspec-1.4.2`

#### Scenario: Lookup deps asset by name

- **WHEN** release `ralph-tui-0.12.0` has asset `ralph-tui-0.12.0-deps.tar.xz`
- **THEN** lookup by that tag and filename succeeds for the reuse path
