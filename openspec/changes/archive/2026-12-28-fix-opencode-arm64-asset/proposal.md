# Proposal

## Why

The `dev-util/opencode` ebuild names `~arm64`, but it cannot be built there. Its archive holds only the amd64 files of the packages it needs, because `update` makes it on amd64. The build stops with `Cannot find module '@opencode/pty-linux-arm64-gnu/bin/opencode-pty'`. The smoke tests run on amd64 only, so nothing noticed this in 2.4.5 or 2.6.7.

## What Changes

- **One archive for amd64 and arm64.** `update` and `rebuild` download opencode's Linux packages for both architectures.
- **Only what the build needs.** The archive holds the packages of the folder that the ebuild builds in, not those of the whole opencode repository. For 2.6.7 it shrinks from 577 MB to 376 MB, although it covers one architecture more.
- **A check before packing.** The manager builds the arm64 program on the building machine, which took 13 seconds for 2.6.7. When that fails, nothing is packed or published. The check is temporary: once a smoke type tests arm64, `just check` fails until the check is removed.
- **A free-space estimate that fits.** The estimate is four times the size of the previous archive. That is already too low for opencode, and a smaller archive would make it worse. opencode gets its own factor.
- **A new revision.** `rebuild opencode` publishes the current version again, so arm64 does not have to wait for the next upstream release.

### Non-goals

- arm64 smoke tests. The check proves that the arm64 program builds, not that it runs.
- One archive per architecture.
- Other packages. No other package with its own archive lacks files for an architecture that its ebuild names.
- The web UI. It stays off from 2.6.0 onward. If it returns, the archive must cover its folder too.
- A check with exactly the Bun version that the ebuild uses. The check uses the Bun of the build image.
- Removing the published release `opencode-2.6.7-r1`.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `bun-deps-assets`: which packages the opencode archive holds, for which architectures, and the arm64 build before packing.
- `update-smoke-gate`: the arm64 build check may exist only while no smoke type tests arm64.
- `disk-space-preflight`: opencode's estimate covers its unpacked packages.

## Impact

- **Manager:** `src/Update/Bun/Cache.hs`, `src/Update/Apply/Materialize.hs`, `src/Update/DiskSpace.hs`, `src/Smoke/Type.hs`, their tests, and the README.
- **Overlay and assets:** a new revision of `dev-util/opencode` and its release. For 2.6.7 that is `-r2`.
- **Users:** arm64 users can build the package. amd64 users build it once more and see no difference, but every later download is about a third smaller.
- **`update`:** each new opencode version downloads about 77 MB more, Bun's arm64 program for the check. Packing and uploading take less time.
- **Order:** apply this before `set-ebuild-architectures`. The two do not depend on each other.
