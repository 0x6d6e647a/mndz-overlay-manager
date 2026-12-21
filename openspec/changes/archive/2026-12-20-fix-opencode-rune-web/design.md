# Design

## Context

See [the proposal](proposal.md) for the held update. The 2.6.3 build log fails in `buildAppArchive` before any installed checks run. Its deps release was never published. All 86,226 entries in the held 550.5 MiB archive are under `node_modules`. A second Bun install would still leave the Rune Web directory missing.

[Upstream's migration](https://github.com/anomalyco/opencode/pull/70567) replaced the browser application that 2.5.1 built from `packages/app`. The [release workflow](https://github.com/anomalyco/opencode/blob/v2.6.5/.github/workflows/release.yml) builds Rune Web once, then supplies `OPENCODE_WEB_DIR` to the CLI jobs. [2.6.6](https://github.com/anomalyco/opencode/releases/tag/v2.6.6) has no standalone web bundle among its release assets. Its [Nix CLI package](https://github.com/anomalyco/opencode/blob/v2.6.6/nix/opencode.nix) uses the upstream headless option.

## Goals / Non-Goals

**Goals**

- Keep both supported 2.5.1 builds working while letting one donor template cross the 2.6.0 boundary and survive further bumps.
- Exercise real default builds under the Portage sandboxes in each eligible native and prefix lane.

**Non-Goals**

- Automating upstream monitoring, changing the manager's materialization or smoke behavior, or waiting for the native client or server migration.
- Making restoration of the UI a prerequisite for closing this repair.

## Decisions

### Q1. Select the UI policy by upstream version in the overlay

Use the same PV comparison in global metadata and in `src_compile`. For PVs below 2.6.0, append `+webui` to `IUSE` and consult `use webui`. For PVs from 2.6.0 onward, short-circuit before the USE query and always pass `--skip-web-ui`. Do not consult the unpacked source to decide metadata. Portage needs the flag list before unpacking. Changing only the default would leave a broken opt-in path. Removing the flag unconditionally would regress 2.5.1.

The highest non-live ebuild supplies the template for a missing PV. The content edit therefore ships as `2.5.1-r1` under `overlay-test-use`. The new upstream version starts at its own revision zero. The manager adjusts keywords, asset URLs, the bun-bin dependency and Bun commands. It preserves the version decision and the `--bun` option (commit `b745400`). Keep `cd packages/cli` as the first compile directory change for the clone-time layout check.

Keep `DepsAndAssets Bun` and the existing InstallTree unpack under `${S}`. Both branches use the pinned Bun with `--bun ./script/build.ts --single --skip-install --skip-ripgrep` and system `sys-apps/ripgrep`. Preserve the compile environment, unstripped ELF, wrapper, completion handling and USE-gated upstream tests. Leave smoke on profile defaults so it sees the same failure a normal installation would encounter.

The [web build](https://github.com/anomalyco/opencode/blob/v2.6.5/packages/desktop/scripts/web.ps1) needs Cargo registry and Git sources, a Wasm target, matching wasm-bindgen, the Rune splitter, auxiliary modules and asset staging. It can download Binaryen. Adding PowerShell alone leaves these inputs unresolved. Reimplementing the pipeline locally would impose toolchain and build costs on each installation. Producing a separate manager-built bundle would introduce another per-release build and publication contract.

### Q2–Q4. Revisit the UI independently

Keep the checklist in section 8 of the native-gate handoff open when the build failure is resolved.

- **Q2.** At handoff review, check release assets, the Nix CLI derivation and upstream web build instructions. Reassess as soon as a version-matched bundle or reproducible offline build is available.
- **Q3.** Restore `webui` as opt-in first. Record three consecutive successful automated bumps with enabled UI verification before promoting it to `+webui`.
- **Q4.** Include a manager change in that restoration. Explicitly exercise the enabled build on native and prefix while opt-in. Fetch HTML, JavaScript and Wasm from the installed server over loopback with no external bundle, verify the response contents and stop the server even on failure. Retain version and search checks for both settings.

## Risks / Trade-offs

- **Loss of browser access.** Headless `opencode serve` retains API routes. Browser requests for the missing UI return 404 by default. The [runtime loader](https://github.com/anomalyco/opencode/blob/v2.6.6/packages/cli/src/app-assets.ts) can read a compatible user-supplied `OPENCODE_WEB_DIR`. The overlay supplies no such directory.
- **False confidence from the donor smoke.** Default 2.5.1 still builds the old UI. Check the generated PV's effective metadata and compile options as well as the update gate. The existing version and offline search checks exercise the installed CLI and system rg. ACP belongs to the optional upstream test suite.
- **Release drift.** Refresh the candidate before publication. A changed upstream build contract needs review if the gate fails. Keep the existing gates intact.

## Migration Plan

Smoke the revised donor, refresh the package cache, and push the signed overlay revision before the targeted update. The update gate can serve staged deps before publication. Standalone smoke cannot fetch the unpublished held archive. Let the updater generate a fresh candidate and prune only as its plan permits.

If the update fails, retain the working donor and investigate the new held entry. If a published donor needs correction, issue the next revision. Leave published distfiles intact.
