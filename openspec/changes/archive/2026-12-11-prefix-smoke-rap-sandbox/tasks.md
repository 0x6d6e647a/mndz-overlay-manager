# Tasks

## 1. Prefix runs turn `sandbox` off

- [x] 1.1 In `prefixMakeConfLines` (`src/Smoke/Container.hs`), write `-sandbox` in place of `sandbox` in the prefix `FEATURES` line, keeping `buildpkg network-sandbox ipc-sandbox pid-sandbox` and the optional `ccache` (design D1). Update the function's doc comment to say `sandbox` is off as in stock RAP and the namespace sandboxes are on. Verify: `rg -n 'buildpkg sandbox' src/Smoke/Container.hs` finds only the native line.
- [x] 1.2 Update `testPrefixSetupScript` and `testPrefixSetupCache` in `test/Test/SmokeContainer.hs` (design D2). The expected `FEATURES` strings use `-sandbox`. The opt-out check becomes two assertions: `-sandbox` is present, and none of `-network-sandbox`, `-ipc-sandbox`, `-pid-sandbox` is. Leave the native setup tests unchanged. Verify: `just coverage SmokeContainer` passes.
- [x] 1.3 Update `README.md`'s prefix runs bullet: `sandbox` is off, as in a stock RAP prefix, because its `LD_PRELOAD` breaks host programs; `network-sandbox`, `ipc-sandbox` and `pid-sandbox` stay on. Keep the user-namespace and probe sentences. Add a `CHANGELOG.md` entry covering the operator-visible effects: no `libsandbox.so` warnings in prefix logs, and packages that failed only on librsvg's configure can pass the prefix gate. Verify: `rg -n "Portage's \`sandbox\`, \`network-sandbox\`" README.md` returns nothing, and the new text matches the delta spec.

## 2. Refresh layer stops requesting `sys-apps/sandbox`

- [x] 2.1 In the refresh script (`src/Smoke/Prefix/Recipe.hs`), drop `sys-apps/sandbox` from the `emerge_owner --noreplace` line and bump `prefixRefreshGeneratorId` to `mndz-overlay-manager-smoke-prefix-refresh-5` (design D3). Update any test that pins the install line or the generator id (`test/Test/SmokePrefix.hs` reads the id through the constant). Verify: `just coverage SmokePrefix` passes, and `rg -n 'sys-apps/sandbox|refresh-4' src test` returns nothing.
- [x] 2.2 Update `README.md`'s refresh layer description ("installs ccache, GNU time, and Portage's sandbox") so it no longer lists Portage's sandbox. Verify: the README sentence lists ccache and GNU time only.

## 3. Spec and gate

- [x] 3.1 Verify `openspec validate prefix-smoke-rap-sandbox --strict` passes, and that `openspec/specs/smoke-prefix-environment/spec.md` with the delta applied has no other text saying `sandbox` is on in prefix.
- [x] 3.2 Run `just check` (the full `hk check` gate) and confirm it passes.

## 4. Verification runs

- [x] 4.1 Run `just run smoke --type prefix cargo-update` on the finished build. Verify:
  - the prefix refresh layer is rebuilt as `-refresh-5`
  - both lanes pass
  - `gnome-base/librsvg-2.62.4::gentoo` (or newer `::gentoo`) is emerged
  - the run's logs contain zero `libsandbox.so' from LD_PRELOAD` lines

  Record the run id in design.md.
- [x] 4.2 Run a full `update --exclude 'openspec rulesync'`. Verify it completes. Record each unit still held and its first failing prefix or native stage, with the run id, in design.md as evidence for a later waiver decision. Fixing those holds is not part of this change.

## 5. Wiki records

- [x] 5.1 Update `computing/projects/mndz-overlay-manager/handoffs/package-failure-prefix-smoke-handoff.md` in the wiki. In 1.2 and 4.7, record that the 2026-12-06 decision to keep the sandbox on is reversed (`-sandbox` matches RAP), citing spike run `20261210T195542-0800-816656.025e` and the 4.1 run. Refresh 8.1 to 8.3 with the 4.2 run's holds. Point to the librsvg drafts in `bugs/gentoo/` and `bugs/librsvg/`. Verify: the handoff names both run ids, and no section still says the sandbox stays on.

## Workflow follow-up

- Archive the change with its delta synced into `openspec/specs/` once every task is done (for example `/mndz-openspec-finish`).
- The operator files the Gentoo and GNOME librsvg reports by hand, from the wiki drafts.
- Decide waivers (openspec, rulesync and any other remaining holds) from the 4.2 evidence, in a separate decision.
