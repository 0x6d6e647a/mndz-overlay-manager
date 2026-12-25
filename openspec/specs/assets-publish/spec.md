# assets-publish Specification

## Purpose

Shared mndz-overlay-assets checksum sidecars, git commit/push, and GitHub release upload for vendor/deps/crates distfiles.

## Requirements

### Requirement: Assets GitHub owner and repo come from origin

When the program talks to the GitHub Releases API for the assets worktree (create release, upload assets, delete a partial release, get release by tag, download a named asset), it SHALL use `{owner}` and `{repo}` parsed from that worktree’s `origin` remote URL. The URL SHALL be `github.com` over SSH or HTTPS (optional `.git` suffix). The program SHALL NOT hardcode a GitHub owner or repository name for those API calls. If `assets-path` is required and `origin` is missing, not `github.com`, or does not parse as `owner/repo`, the program SHALL hard-fail with an error that names the remote problem before mutating overlay or publishing releases.

#### Scenario: SSH origin selects the API repo

- **WHEN** `assets-path` `origin` is `git@github.com:alice/overlay-assets.git` and a package publishes a GitHub release
- **THEN** create/upload uses `alice/overlay-assets`
- **AND** it does not use a different hardcoded owner or repo

#### Scenario: HTTPS origin selects the API repo

- **WHEN** `assets-path` `origin` is `https://github.com/alice/overlay-assets`
- **THEN** Releases API paths use `alice/overlay-assets`

#### Scenario: Non-github origin hard-fails assets publish

- **WHEN** `update` will publish assets and `origin` is not a `github.com` owner/repo URL
- **THEN** the program logs an error and does not create a GitHub release

### Requirement: Checksum sidecars use basename only

When writing operator checksum files for a published distfile, the program SHALL compute SHA-256, SHA-512, and BLAKE3-256 digests in a single streaming pass over the file and write three sidecars named `{distfile}.sha256`, `{distfile}.sha512`, and `{distfile}.b3`. Each file SHALL contain one line of the form `{lowercase-hex}  {basename}` where `{basename}` is the distfile name without directory components.

#### Scenario: Sidecar line format

- **WHEN** hashing `crush-0.76.0-vendor.tar.xz`
- **THEN** the `.sha512` file content uses the tarball basename only (not an absolute path) after two spaces following the hex digest

#### Scenario: Three algorithms produced

- **WHEN** hashing completes for a vendor tarball
- **THEN** `.sha256`, `.sha512`, and `.b3` sidecars all exist for that tarball name

### Requirement: Assets repository layout

Checksum sidecars SHALL be written under the assets worktree at `{category}/{package}/{distfile}.{sha256,sha512,b3}` matching existing mndz-overlay-assets layout. Historical sidecars for older versions SHALL be left in place; new versions add new files.

#### Scenario: Path for dolt vendor hashes

- **WHEN** publishing `dolt-2.1.7-vendor.tar.xz` for `dev-db/dolt`
- **THEN** sidecars are created under `dev-db/dolt/` in the configured assets worktree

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

### Requirement: Pin-keyed rusty-v8 publish identity

When publishing a rusty_v8+submodules snapshot, the program SHALL use a pin-keyed identity that is not an overlay `{category}/{package}`:

- checksum sidecars under `{assets-root}/rusty-v8/{distfile}.{sha256,sha512,b3}`
- signed assets commit message `rusty-v8: ${ver}` (crate version, no leading `v`)
- GitHub `tag_name` = `rusty-v8-${ver}`
- GitHub release `name` = `rusty-v8-${ver}`
- GitHub release `body` = `rusty-v8: ${ver}`
- uploaded asset basename `rusty-v8-${ver}-with-submodules.tar.xz`
- `target_commitish` = the git commit that added those sidecars (not a later `main` HEAD)

Overlay DepsAndAssets packages SHALL keep `{category}/{package}` layout, `category/package: version` commits, and `{category}/{pn}-{pv}` release names. The program SHALL NOT create overlay category `dev-util` (or any other category) for rusty-v8. The program SHALL NOT attach the snapshot to a `codex-${PV}` release.

When crates publish and rusty-v8 harvest both run for one Codex unit, they SHALL be two complete commit-push-release cycles (crates, then rusty-v8) so each tag points at the commit that added its sidecars.

#### Scenario: rusty-v8 release metadata

- **WHEN** publishing snapshot version `150.5.0`
- **THEN** the GitHub release tag and name are both `rusty-v8-150.5.0`
- **AND** sidecars are written under `rusty-v8/` in the assets worktree
- **AND** the assets commit message is `rusty-v8: 150.5.0`

#### Scenario: Not a Codex release asset

- **WHEN** Codex full-path publishes crates for PV `0.153.4` and reuses rusty_v8 `150.4.0`
- **THEN** GitHub release `codex-0.153.4` does not gain a rusty-v8 tarball asset

#### Scenario: Tag points at the sidecar commit

- **WHEN** rusty-v8 sidecars are committed and then a later assets commit lands on `main` before the GitHub release is created
- **THEN** tag `rusty-v8-${ver}` still names the commit that added the rusty-v8 sidecars

### Requirement: Assets critical section across packages

When multiple packages publish to the same assets worktree concurrently, git index mutations, commits, pushes, and release creation for that worktree SHALL be mutually excluded so only one package holds the assets critical section at a time. Tarball builds outside the critical section MAY still run in parallel.

#### Scenario: Two Go packages do not interleave assets git

- **WHEN** two `DepsAndAssets` packages finish tarballs at the same time
- **THEN** their assets commit/push/release steps do not interleave on the shared assets worktree

### Requirement: Crates tarball assets use same publish spine

When publishing a Cargo crates distfile `{pn}-{pv}-crates.tar.xz`, the program SHALL use the same checksum sidecars layout, signed assets commit message form `category/package: version`, git push, and GitHub release upload behavior as for Go vendor and npm/Bun deps distfiles, with release tag `{pn}-{pv}` and asset basename `{pn}-{pv}-crates.tar.xz`.

#### Scenario: mise crates release asset name

- **WHEN** assets publish completes for `dev-util/mise` at PV `2026.7.5`
- **THEN** the GitHub release tag is `mise-2026.7.5` and the uploaded asset basename is `mise-2026.7.5-crates.tar.xz`

#### Scenario: Sidecars under category package

- **WHEN** publishing `hk-1.50.0-crates.tar.xz` for `dev-util/hk`
- **THEN** sidecars are created under `dev-util/hk/` in the configured assets worktree

### Requirement: Forward-compatible publish API

Assets hashing, worktree commit/push, and release upload SHALL accept one or more distfile paths and package coordinates (`category`, `package`, version, asset filename(s)) without assuming Go-only filename suffixes in the core publish helpers, so npm/bun `-deps.tar.xz`, cargo `-crates.tar.xz`, and companion files such as `{pn}-{pv}-models.json` can reuse the same path. Single-asset publishers SHALL remain supported.

#### Scenario: Non-vendor filename accepted by layout helper

- **WHEN** a caller requests sidecar paths for `openspec-1.4.2-deps.tar.xz` under `dev-util/openspec`
- **THEN** the layout helper returns paths under `dev-util/openspec/` for that basename

#### Scenario: Models filename accepted by layout helper

- **WHEN** a caller requests sidecar paths for `opencode-1.18.4-models.json` under `dev-util/opencode`
- **THEN** the layout helper returns paths under `dev-util/opencode/` for that basename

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

### Requirement: Models distfile release assets

When publishing a models companion distfile for a package that requires it, the GitHub release asset filename SHALL be `{pn}-{pv}-models.json` (overlay package name and PV without revision). Checksum sidecars, assets-repo layout paths, release tag `{pn}-{pv}`, and commit message `category/package: version` SHALL use the same rules as other distfiles and SHALL share the release with the package’s deps (or other) assets for that PV.

#### Scenario: opencode models release asset name

- **WHEN** publishing version `1.18.4` of package name `opencode` with a models snapshot
- **THEN** the uploaded models asset name is `opencode-1.18.4-models.json` and the release tag is `opencode-1.18.4`

#### Scenario: Lookup models asset by name

- **WHEN** release `opencode-1.18.4` has asset `opencode-1.18.4-models.json`
- **THEN** lookup by that tag and filename succeeds for download

### Requirement: Lookup release by tag and download named asset

The assets/release client SHALL support (via injectable operations suitable for tests) looking up a GitHub release on the assets repository by tag name and, when the release exists, locating an asset by exact filename and downloading its bytes to a caller-chosen path. Lookup SHALL use the configured assets owner/repo and the same authentication token rules as release create when the repository or API requires it. Absence of the release or of the named asset SHALL be reported as a distinct not-found outcome (not as a generic hard failure that implies publish failure).

#### Scenario: Release and asset found

- **WHEN** the assets repo has release tag `beads-1.0.5` with asset `beads-1.0.5-vendor.tar.xz`
- **THEN** lookup by that tag and filename succeeds and download writes the asset body to the requested path

#### Scenario: Missing tag is not-found

- **WHEN** no release exists for tag `beads-9.9.9`
- **THEN** lookup reports not-found without creating a release

#### Scenario: Tag exists but wrong asset name is not-found

- **WHEN** release `crush-0.84.0` exists but has no asset named `crush-0.84.0-vendor.tar.xz`
- **THEN** lookup for that exact asset name reports not-found

### Requirement: Deps distfile release assets

When publishing an npm or Bun dependency tarball, the GitHub release asset filename SHALL be `{pn}-{pv}-deps.tar.xz` (overlay package name and PV without the ebuild revision). Checksum sidecars, assets-repo layout paths, release tag `{pn}-{pv}`, and commit message `category/package: version` SHALL use the same rules as vendor distfiles. Core publish helpers SHALL accept the deps basename without assuming a `-vendor` suffix. In these names, `{pv}` includes the assets revision when the ebuild has one, as specified by `deps-assets`.

#### Scenario: openspec release asset name

- **WHEN** publishing version `1.4.2` of package name `openspec`
- **THEN** the uploaded release asset name is `openspec-1.4.2-deps.tar.xz` and the release tag is `openspec-1.4.2`

#### Scenario: Lookup deps asset by name

- **WHEN** release `ralph-tui-0.12.0` has asset `ralph-tui-0.12.0-deps.tar.xz`
- **THEN** lookup by that tag and filename succeeds for the reuse path

### Requirement: Existing release tag blocks required full publication

When a `DepsAndAssets` PV requires full materialization/publication, the program SHALL permit that full path only when the target assets release tag does not exist at classification and route revalidation. If initial classification finds the tag because its required asset set is partial, or because a complete release cannot be reused for another forced-full reason, update SHALL hard-fail that package before materialize-image admission. If a tag or route mismatch is first observed during the pre-unit recheck, update SHALL hard-fail before that PV's local assets/overlay mutation or remote publication. The failure SHALL identify the assets owner, repository, and release tag and SHALL direct the operator to remove or repair the conflicting release externally before retrying.

The program SHALL NOT upload into, replace assets on, delete, or recreate a release tag observed before the full-publication attempt or at its route recheck. This SHALL NOT remove the existing best-effort rollback deletion of a release created by the current attempt when a later upload fails. A GitHub tag created externally after the final recheck MAY still cause release creation to fail after assets-repository work; existing partial-success diagnostics apply. `outdated` MAY continue reporting the package as needs-work but SHALL NOT describe a partial or forced-full release as reusable.

For `dev-util/opencode`, the required asset set is the deps tarball only. Presence or absence of a models.json companion on an existing tag SHALL NOT by itself classify the release as a partial required set.

#### Scenario: Partial release blocks full publication

- **WHEN** a DepsAndAssets release tag exists but lacks a still-required asset basename (not an unrequired extra such as opencode models.json)
- **THEN** initial classification hard-fails the package before image admission and identifies the conflicting release tag

#### Scenario: Opencode deps present is complete

- **WHEN** an opencode release tag contains its deps asset and may or may not contain a models.json file
- **THEN** classification does not hard-fail solely because models.json is missing or extra

#### Scenario: Complete release blocks forced-full publication

- **WHEN** every required release asset exists but the PV requires full materialization because no reuse-write floor can be derived
- **THEN** update hard-fails before materialization rather than mutating the existing release or pretending the unit can reuse

#### Scenario: Route race does not switch materialize class

- **WHEN** a PV was admitted as full but its release tag appears before that PV's mutation recheck
- **THEN** update hard-fails before that unit's assets/overlay mutation rather than switching to reuse or publishing into the tag

#### Scenario: Current-attempt upload rollback remains allowed

- **WHEN** the manager creates a previously absent release and a subsequent asset upload fails
- **THEN** it may best-effort delete that newly created release as already required, despite not deleting pre-existing releases

#### Scenario: Missing release permits full publication

- **WHEN** a PV requires full materialization and its target release tag does not exist
- **THEN** the normal full materialize and new-release publication path remains eligible

### Requirement: Published assets are verified at their download URL

After a unit's release upload and before its overlay commit, the program SHALL download each published asset from the exact assets URL written in the unit's ebuild and compare its size and hashes with the unit's Manifest. A missing asset or a mismatch SHALL hard-fail the unit, and the unit SHALL be held as specified by `held-units`.

#### Scenario: Asset matches

- **WHEN** `https://github.com/<owner>/<assets-repo>/releases/download/hk-2.13.0/hk-2.13.0-crates.tar.xz` downloads with the size and hashes in `dev-util/hk/Manifest`
- **THEN** the unit proceeds to its overlay commit

#### Scenario: Asset not downloadable

- **WHEN** that URL returns HTTP 404 after the release upload succeeded
- **THEN** the unit hard-fails naming the URL, no overlay commit is created, and the unit is held with reason `verify`

#### Scenario: Reuse path is not re-verified here

- **WHEN** a unit took the reuse path
- **THEN** this verification is not run, because its gate already fetched the published asset

### Requirement: Assets worktree must be in sync with upstream before a publishing run

When at least one unit that needs work will attempt `DepsAndAssets` apply, `update` SHALL fetch the assets worktree's upstream before any overlay mutation or materialize `docker build`. It SHALL exit with status `1` when the assets worktree's current branch is detached, has no upstream, or is ahead of, behind, or diverged from its upstream. The error SHALL name the state.

#### Scenario: Leftover unpushed assets commit

- **WHEN** an earlier run crashed after an assets commit and before its push, and a DepsAndAssets package needs work
- **THEN** `update` exits with status `1` before mutating any package, naming the assets branch as ahead of its upstream

#### Scenario: No assets publish this run

- **WHEN** only `GitMvAndManifest` packages need work
- **THEN** `update` does not fetch the assets repository

### Requirement: Assets publication failure stops unit progression

If sidecar preparation, assets commit, push, release creation, or upload fails after the gate, the unit SHALL hard-fail and be held as specified by `held-units`. It SHALL perform no later publish or verification step and create no overlay commit. Existing cleanup of a release created by the failed attempt still applies.

#### Scenario: Secondary release upload fails

- **WHEN** the crates release completes and the rusty_v8 upload fails for the same full-path unit
- **THEN** the completed release remains available and the unit is held without verifying downloads or committing to the overlay
- **AND** the failed release receives the existing best-effort cleanup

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
