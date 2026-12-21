# Proposal

## Why

Run `20261217T113850-0800-3794094.6109` held `dev-util/opencode-2.6.3` in the native tilde lane because the default build could not find Rune Web. Since [2.6.0](https://github.com/anomalyco/opencode/releases/tag/v2.6.0), the CLI expects a separately built Rust/WebAssembly application that the overlay's Bun dependency archive does not supply.

## What Changes

- Publish `opencode-2.5.1-r1` in the sibling overlay. Preserve the working default `+webui` and explicit `-webui` paths for 2.5.1.
- **BREAKING** From 2.6.0 onward, omit `webui` from the ebuild's effective `IUSE` and compile with `--skip-web-ui`. Users upgrading from a UI-enabled build lose the bundled browser interface. The terminal client and server API remain available.
- Smoke the revision, then let `update opencode` select, gate and publish the latest eligible release using the revised template. Record the conditions for restoring the UI separately from the repair's completion criteria.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `bun-deps-assets` defines the version-dependent opencode compile contract, including headless builds when the ebuild offers no web flag.

## Impact

- **mndz-overlay** carries the ebuild revision and its package cache. The revision reuses the existing 2.5.1 distfiles. The next version inherits the build policy.
- **mndz-overlay-assets** publishes the selected version's usual InstallTree deps archive through the existing gated workflow.
- **mndz-overlay-manager** records the plan and the overlay contract. The Haskell code, smoke definitions, CLI and configuration stay unchanged.

## Non-goals

- Building or redistributing Rune Web, adding a PowerShell or Rust toolchain, or packaging the preview native CLI.
- Changing `DepsAndAssets Bun`, forcing USE settings in smoke, relaxing the network sandbox or suppressing test failures.
- Resuming the held patch, pinning the update to a specific release or addressing other held packages.
