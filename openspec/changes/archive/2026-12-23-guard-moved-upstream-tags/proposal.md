# Proposal

## Why

`dev-util/opencode` 2.6.7 cannot be installed. The manager bumped it to a git tag that had no GitHub release. Upstream then deleted that tag and recreated it on another commit, so the source archive no longer matches the Manifest. Planning accepts any version tag, nothing notices a published tag that moves later, and nothing can repair one.

## What Changes

- **Release rule:** a new upstream version of a GitHub-sourced `DepsAndAssets` package is considered only when its tag has a full GitHub release. Versions already in the overlay are exempt.
- **Skipped versions are reported:** at info level at first, and as a warning once the tag's commit is more than 24 hours old. A tag whose commit is older than that of the newest local version stays at info level.
- **Commit line:** each ebuild that downloads a tag archive records the upstream commit in a comment. `update` and `rebuild` write it and check it against the downloaded archive. The 32 existing ebuilds get it once, by hand.
- **Moved-tag check:** `outdated` and `update` warn when a published tag points to another commit or is gone. It needs no extra requests, because the tag list already carries the commits.
- **New command `rebuild PACKAGE...`:** rebuilds a package's current version as the next ebuild revision, with new assets, through the same smoke gate and signed publish as `update`. It repairs moved tags and replaces bad assets.
- **Assets revision:** rebuilt assets get their own release and file names, such as `opencode-2.6.7-r1`. The ebuild names the revision in `ASSETS_REV`. Existing releases are never deleted or overwritten.
- **Metrics:** one event per skipped version or moved tag, and totals in the run footer.
- **opencode:** the last task publishes `2.6.7-r1` with `rebuild opencode`.

## Non-goals

- Choosing a version on the command line. `rebuild` takes package targets only and works on the versions already in the overlay.
- Repairing a moved tag automatically. The operator runs `rebuild`.
- `GitMvAndManifest` and `Unsupported` packages. They have no assets to rebuild, and no ebuild of theirs that the manager updates downloads a tag archive.
- Release rules for npm-sourced packages.
- Detecting replaced files on upstream release pages.
- Editing `install-ralph-tui-runtime`. It should later use `rebuild` instead of deleting its release, as a separate edit.

## Capabilities

### New Capabilities

- `upstream-tag-guard`: which upstream tags are trusted, how the published commit is recorded, and how skipped versions and moved tags are reported.
- `rebuild-command`: what `rebuild` selects, builds, refuses and publishes.

### Modified Capabilities

- `runtime-lanes`: newer candidates of a GitHub source need a full release.
- `deps-assets`: asset names and URLs may carry an assets revision.
- `assets-publish`: release tags, names and asset lookup follow the assets revision.
- `check-cache`: a deps entry keeps the skipped versions and tag commits, so cached runs repeat the messages.
- `run-metrics`: `rebuild` records a run; new `upstream_tag` event and totals.
- `cli-help`: `rebuild` appears in the top-level help and has its own.
- `project-docs`: the README documents `rebuild` and the messages.

## Impact

- **Manager code:** `src/Update/GitHub.hs`, `src/Update/Deps/Plan.hs`, `src/Update/Go/Plan.hs`, `src/Update/Go/Lanes.hs`, `src/Update/CheckCache.hs`, `src/Update/Check.hs`, `src/Update/Adequacy.hs`, `src/Update/EbuildEdit.hs`, `src/Update/Assets/Layout.hs`, `src/Update/Manifest/Dist.hs`, `src/Update/Apply/`, `src/Update/Spine.hs`, `src/CLI/Parser.hs`, `app/Main.hs`, and their tests.
- **Requests:** one GitHub API request per newer version tried, plus one per skipped version for its commit date.
- **Overlay** (separate repository, signed commits): a comment line in 32 ebuilds with their md5-cache, then `opencode-2.6.7-r1`.
- **Assets repository:** a new release `opencode-2.6.7-r1` (about 577 MB). The old release stays.
- **Order:** applied before `install-ralph-tui-runtime`, `fix-concurrent-run-sweep` and `fix-prefix-cmake-language-server`.
- **Until the backfill is done**, do not run `eclean`. The manager's cache holds the original opencode archive, which proves its old commit.
