# Design

## Context

See proposal.md for the motivation. The facts that shape the approach:

- `DepsAndAssets` planning lists every version tag through `dpoListVersions` (Go, npm, Bun, Cargo, Sbcl) or `listGitHubRawTags` (Uv, Pdm). `buildCandidates`, the Go planner and the Uv/Pdm walk each try versions newest first and stop once every lane has a target.
- The `/tags` pages these already download carry `commit.sha` for each tag, for annotated tags too. The code discards it.
- 28 packages (32 ebuilds) download `archive/refs/tags/…`. All are `DepsAndAssets`.
- A GitHub tag archive starts with a tar comment holding its commit. All 25 such archives in the manager's cache had a readable one, and 24 matched upstream; the other was opencode.
- `ebuild … manifest` keeps an existing `DIST` record when the file is absent, and when the file's size matches. Replacing a record needs both the record and the cached file gone.
- Asset names come from two functions, `releaseTag` and `distfileTarballName`, both given the PV as text.
- A content-fix unit already writes the next `-rN`, runs the gate and publishes.

## Goals / Non-Goals

**Goals:**

- No extra GitHub request for a package that is up to date.
- `rebuild` reuses the update spine. It adds a way to choose units, not a second pipeline.

**Non-Goals:**

- Checking upstream signatures or release attestations.
- Moving existing assets to new names.

## Decisions

### D1. Tag lists keep their commits

`fetchAllTagNames` returns name and commit pairs, and `dpoListVersions` and the raw-tag listing pass them on. npm versions have no commit. The commits of local and planned versions go into a new optional field of `RuntimeLanePlan`, next to the versions skipped under D2.

Alternative: `git ls-remote` or GraphQL per package. Both work, but add requests for data planning already has.

### D2. Release check inside the newest-first walks

A shared helper runs before the runtime probe for each candidate newer than every local version. It asks `GET /repos/{owner}/{repo}/releases/tags/{tag}` with the raw tag spelling. 404 or `prerelease: true` skips the version; drafts already answer 404. Other errors end planning like a failed probe, and rate limits trip the existing latch. For a skipped version it reads the commit date from `/commits/{sha}`. When anything was skipped, it reads the date of the newest local version's commit once.

The three walks call the same helper. `DepsPlanOps` and `PlanOps` get an injectable operation for it, so tests need no network.

Alternatives: the full release list costs several pages for repositories with many prereleases; `releases/latest` alone cannot serve a lane that needs an older version.

### D3. Findings are data, logged once at the end

Planning returns skipped versions and tag commits. A pure function turns the plan, the local ebuild texts and the current time into findings: no release, moved, or missing. `outdated` and `update` log them and write the metrics events. Age is judged there, so a cached plan gives the right level.

A skipped tag whose commit is older than the newest local version's is only an info message. The first run on the real overlay showed why: `badger` has a tag `v20.07.0` from 2020 and `dolt` a tag `v040.15` from 2022. Both sort above every current version and never got a full release, so they would warn on every run. Alternative: a list of ignored tags per package. Rejected because it needs upkeep, and the commit dates already tell the two cases apart.

The cached deps payload gains the new field. For a GitHub source, an entry without it is a miss. The cache file's `version` stays 1, as it did when the Cargo floor snapshots were added.

### D4. Commit line format

`# Upstream commit: <40 hex>` goes directly above `SRC_URI=`. One helper in `EbuildEdit` reads, inserts and replaces it. It applies only if the ebuild has a GitHub tag archive URL after `${PV}`, `${PN}` and `${P}` are expanded; the same expansion gives the tag to look up.

Alternatives: a sidecar in the assets repository needs a commit there even when assets are reused; a local state file is lost on another machine; the cached archive disappears with `eclean`.

### D5. Archive check around Manifest regeneration

In `publishOverlayBody`, around `ebuildRun`:

1. If the archive is in the manager distfiles and its commit differs from the planned one, delete it. `rebuild` always deletes it.
2. For `rebuild` only, remove the `DIST` records of this version's upstream files, with a pure helper in `Update.Manifest.Dist`.
3. Run `ebuild … manifest`.
4. Read the archive's commit and compare it with the planned one.

The commit is read by decompressing the start of the file with `zlib`, which is already in the build through `http-client`, and parsing the tar comment header. This needs no host tool. Checking after the download also covers a tag that moves between the dependency build and the download.

Step 1 deletes only a file in the manager's private cache that can be downloaded again. Without a commit line, for example a crates.io source, steps 1 and 4 do nothing.

### D6. Assets revision as part of the asset version

`releaseTag` and `distfileTarballName` keep their shape. Callers pass an asset version, which is the PV plus `ASSETS_REV` from the ebuild (or the new revision, for `rebuild`), instead of the bare PV. Classification, reuse lookup, adequacy, staging, sidecars and publication then follow without a special case.

In the ebuild, `ASSETS_REV="-r1"` stands above `SRC_URI`. The URL rewrite adds `${ASSETS_REV}` after `${PV}` in package-owned tags and file names, and after `${P}` in other uses of those names. Seven ebuilds name the tarball in `src_unpack`. A new PV removes the variable and every use.

Alternatives: `${PVR}` would force new assets for each packaging fix; keeping the old file name would clash with cached copies and with the Manifest.

### D7. `rebuild` reuses the spine

The command resolves targets, refuses packages that are not `DepsAndAssets`, and then enters `runUpdatePhases` with a planning mode:

- candidates are the local versions only, planned live without the check cache;
- the versions to build are those with a moved or missing tag, or all of them if there are none;
- those versions are forced full and get the new revision as asset version, so classification finds no release and takes the full path;
- a selected version without a lane fails, and so does a moved tag without a full release or a missing tag. Since a version cannot be named, such a version fails on its own and the package's other selected versions go on;
- the plan's prune and unselected versions are left alone.

If the release for the new asset version already exists, the existing "cannot be reused or fully published" failure applies. As in `update`, it stops the whole package before any change.

The plan is not stored in the check cache: it leaves out newer upstream versions, so a later `outdated` would not report them.

The comparison of both commits is logged as a warning, because info lines are hidden by default.

Alternative: a flag on `update`. Rejected because `update` does nothing without a newer version, and a flag would mix two jobs.

### D8. Content fixes on a moved tag fail early

`update` compares the planned commit with the commit line before a content-fix unit writes anything. Without this, the unit would record a new archive nobody approved, or fail late in the gate.

## Risks / Trade-offs

- [Upstream never publishes releases for a new package] → Its bumps stop. All 33 current GitHub `DepsAndAssets` packages publish them. The warning after 24 hours shows it.
- [GitHub changes its archive format or drops the comment] → Versions fail before the gate with a clear message, and nothing wrong is published.
- [A package with many rejected newer versions] → One extra request per version tried, and one per package with a skipped version. The rate-limit latch still applies.
- [Users with the old source archive cached] → The upstream file name is unchanged, so Portage reports a mismatch and downloads it again.
- [Every rebuild uploads all assets] → 577 MB for opencode. Accepted in exchange for always matching the source.
- [An older manager build runs after the backfill] → It would copy the previous commit line into a new version, and the next `outdated` would report a moved tag. Build and use the new version before the backfill.
- [`fix-concurrent-run-sweep` also modifies the run-metrics requirement "Event file is JSON Lines with a schema version"] → After this change is archived, refresh that delta so `upstream_tag` is kept.

## Migration Plan

1. Land the manager code. Ebuilds without a commit line work as before.
2. Add commit lines to the 32 ebuilds, with opencode 2.6.7 at its original commit `adc701182843aa571988547015c31c3117d3b82f`.
3. Confirm that `outdated` reports opencode, then run `rebuild opencode`.

Rollback: revert the manager commit. Commit lines are comments, and `ASSETS_REV` is plain ebuild code, so published ebuilds keep installing. An older build does not understand `ASSETS_REV`, so `opencode-2.6.7-r1` should not be updated with one.
