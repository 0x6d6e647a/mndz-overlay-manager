# Proposal

## Why

Prefix smoke runs turn Portage's `sandbox` feature back on, which a stock RAP Gentoo Prefix leaves off. Its `LD_PRELOAD=libsandbox.so` is a bare name that only the prefix loader resolves. Every host-loader process in a build, such as `/usr/bin/env` reached through a `#!/usr/bin/env` shebang, prints an `ld.so` warning to stderr and runs unsandboxed anyway. librsvg's meson configure treats that warning as fatal. Every package that reaches librsvg through GTK fails in prefix for a reason prefix users don't see, and `update` holds those units: cargo-update, cargo-outdated, grok-bot-bin and kiro-ide-bin (handoff section 4.7).

A spike on 2026-12-10 (smoke run `20261210T195542-0800-816656.025e`) ran prefix with `-sandbox` and kept the namespace sandboxes. In both lanes of `dev-util/cargo-update`, `gnome-base/librsvg-2.62.4::gentoo` built unmodified, with zero sandbox warnings. So the failure is an artifact of the smoke environment. It does not need an overlay copy of librsvg or a package waiver.

## What Changes

- Prefix smoke runs, standalone and gated, turn Portage's `sandbox` off explicitly (`-sandbox`), matching stock RAP. `network-sandbox`, `ipc-sandbox` and `pid-sandbox` stay required, and the prefix sandbox probe is unchanged. Native runs are unchanged and keep `sandbox` on.
- The prefix refresh layer no longer explicitly installs `sys-apps/sandbox`. Portage still pulls it in as a dependency. The refresh generator identity changes, so each host rebuilds the refresh layer once. The bootstrap layer is not rebuilt.
- README and CHANGELOG describe the prefix sandboxes as they now are.
- The wiki prefix-smoke handoff records the change and the verification results.

No CLI flag is added. An earlier idea, `update --smoke-type`, was dropped, so `update` keeps gating every unit on both smoke types. No package is declared prefix-unsupported. Waivers are decided after the verification run.

## Non-goals

- Adding `update --smoke-type` or any option that leaves out a smoke type.
- Lane-specific prefix-unsupported declarations.
- Declaring any package prefix-unsupported, including openspec and rulesync, which are held by nodejs 26 (handoff section 4.6).
- Fixing overlay ebuild defects that prefix finds, such as unprefixed paths, the host loader in `-bin` packages, and `groupadd`. Those are overlay work, tracked in the handoff.
- Changing native smoke's sandboxes.
- Filing the Gentoo and GNOME librsvg reports. The operator files them by hand, from the drafts in the wiki.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `smoke-prefix-environment`: the prefix sandbox requirement changes from "`sandbox`, `network-sandbox`, `ipc-sandbox` and `pid-sandbox` on" to "`sandbox` off, as in a stock RAP prefix, with `network-sandbox`, `ipc-sandbox` and `pid-sandbox` on".

## Impact

- Code: `src/Smoke/Container.hs` (`prefixMakeConfLines`) and `src/Smoke/Prefix/Recipe.hs` (the refresh script's install line and `prefixRefreshGeneratorId`).
- Tests: `test/Test/SmokeContainer.hs` (prefix setup script assertions, including the current "no sandbox opt-out" check). Native setup tests are unchanged.
- Operators: the first prefix run after upgrading rebuilds the refresh layer, which takes hours (`emerge -uDN @world`). Prefix runs no longer print thousands of `libsandbox.so` warnings per run. Packages that failed only on librsvg's configure can now pass the prefix gate.
- Docs: `README.md` (prefix environment and refresh layer sections) and `CHANGELOG.md`.
- Outside the repo: the wiki handoff `package-failure-prefix-smoke-handoff.md` (sections 1.2, 4.7, 8.1 to 8.3).
