# Proposal

## Why

`dev-util/ralph-tui` 0.12.0-r2 installs only `cli.js`. The modules it imports (`react`, `@opentui/core`, `@opentui/react`), its themes and its skills are missing. It appears to work only because Bun downloads the modules at runtime. Offline it exits with `Cannot find package 'react'`, and in a Gentoo Prefix `/usr/bin/ralph-tui` points at the host.

The published deps asset also has no arm64 UI library, although the ebuild is keyworded `~arm64`. 0.12.0 is still upstream's latest release, so no version bump will trigger a rebuild. The assets have to be rebuilt for the same version.

## What Changes

- Overlay: the package installs the whole program under `/usr/lib/ralph-tui`, with a launcher in `/usr/bin` that works natively and in a prefix.
  - It installs a fixed list of modules (about 25 MB in total), not all of `node_modules` (237 MB).
  - `LICENSE` covers the bundled code.
  - The sound clips move behind a new `ralph-sounds` USE flag, off by default, because no license for them was found.
- Manager: BunCache deps assets hold the Linux packages for every CPU, so one asset serves amd64 and arm64.
- Manager: three new offline smoke checks for ralph-tui beside `version`: `skills`, `info` and `tui`.
- Release: `rebuild ralph-tui` builds the 0.12.0 deps asset again and publishes it as a new release, `ralph-tui-0.12.0-r4`. This needs two overlay revisions: `-r3` (new layout, old asset, amd64 only) and `-r4` (new asset, amd64 and arm64). The old release stays.
- **BREAKING** for `ralph-tui` users: the `ralph` notification sound needs `USE=ralph-sounds` and acceptance of `all-rights-reserved`. Without the flag, that mode logs a warning and plays nothing.

## Non-goals

- Fixing ralph-tui's known `src_test` failures.
- Switching ralph-tui to InstallTree packaging, or bundling every module into `cli.js`.
- Deleting or overwriting the release `ralph-tui-0.12.0`.
- Any change to how `update` or `rebuild` work, or any new CLI option.
- The missing arm64 libraries in the `dev-util/opencode` asset. That package uses InstallTree and is recorded as a follow-up.
- An arm64 smoke run. The gate runs on amd64 only.

## Capabilities

### New Capabilities

- `dev-util-ralph-tui-seed`: what the `dev-util/ralph-tui` package installs, how it starts, and its license, USE flag and architecture rules.

### Modified Capabilities

- `bun-deps-assets`: a BunCache asset holds the Linux packages for every CPU.
- `smoke-checks`: the `dev-util/ralph-tui` definition gains the `skills`, `info` and `tui` checks.

## Impact

- Manager: `src/Update/Bun/Cache.hs`, `src/Smoke/Definitions.hs` and their tests. No CLI or configuration change.
- Overlay (`mndz-overlay`, separate repository, signed commits): `dev-util/ralph-tui` ebuild, `metadata.xml`, Manifest and md5-cache.
- Assets (`mndz-overlay-assets`): a new GitHub release, `ralph-tui-0.12.0-r4` (about 36 MB). The release `ralph-tui-0.12.0` stays as it is.
- Wiki: the ralph-tui handoffs and the old republish procedure.
- Order: apply after `fix-prefix-cmake-language-server`, which edits the same smoke definitions and tests. The `rebuild` command it uses is already in place (`guard-moved-upstream-tags`).
