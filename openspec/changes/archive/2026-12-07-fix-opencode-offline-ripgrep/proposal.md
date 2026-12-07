# Proposal

## Why

`update` cannot ship `dev-util/opencode` 2.4.5. Its build script now downloads ripgrep from GitHub to embed in the binary, and the Portage build has no network, so the native smoke gate fails in the compile phase. Upstream provides `--skip-ripgrep` for builds that supply their own `rg`, and the ebuild already depends on `sys-apps/ripgrep`.

Two manager gaps surfaced in the same package:

- The versioned-Bun rewrite changes the `--bun` option into `--bun-<version>` on every bump.
- The opencode smoke definition only checks `--version`, so it would pass a build whose file search cannot find `rg`.

## What Changes

- Publish a `dev-util/opencode-2.4.3-r1` overlay revision that passes `--skip-ripgrep` to both `build.ts` calls, restores `--bun`, and gives those calls a `die` message. The updater uses it as the template for 2.4.5.
- Make the versioned-Bun rewrite change only `bun` commands and leave options such as `--bun` unchanged.
- Add an offline `search` check to the opencode smoke definition. It passes only when the installed opencode finds a file using the system `rg`.
- Run `update` for `dev-util/opencode` so 2.4.5 passes the native and prefix gates and is published.

## Non-goals

- Bundling ripgrep in the package, or adding its archive to `SRC_URI`.
- Having the manager add `--skip-ripgrep` or other package-specific build flags to ebuilds.
- Repairing an existing `--bun-<version>` automatically. The overlay revision corrects the only affected ebuild.
- Improving how the manager summarizes a build failure that has no `die` message.
- Fixing the other packages held by the same run (wordcraft, cargo-llvm-cov, and the prefix failures).

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `bun-deps-assets`: the opencode build uses the system ripgrep instead of downloading one, and the versioned-Bun rewrite leaves command options unchanged.
- `smoke-checks`: the opencode definition gains an offline file search check.

## Impact

- **Manager:** the Bun rewrite in `src/Update/EbuildEdit.hs`, the opencode definition in `src/Smoke/Definitions.hs`, and their tests.
- **Overlay (sibling `mndz-overlay` repository):** `dev-util/opencode` ebuild, Manifest and md5-cache. The revision must be pushed before `update` runs, because `update` refuses an overlay that is ahead of its upstream.
- **Users:** anyone who syncs between the `2.4.3-r1` and 2.4.5 commits rebuilds 2.4.3 with no functional change.
- **Dependencies, CLI and configuration:** unchanged.
