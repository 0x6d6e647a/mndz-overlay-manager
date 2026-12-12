# Proposal

## Why

`update` run `20261211T131853-0800-1221445.749b` held `dev-build/node-gyp` 13.2.0 because its prefix gate failed: the generated `/usr/bin/node-gyp` wrapper runs `node /usr/lib64/node_modules/node-gyp/bin/node-gyp.js`, a path that loses `EPREFIX`. Fourteen other units failed with node-gyp's error and were never gated. `dev-util/claude-agent-acp` builds its launcher the same way, and `dev-util/autolith` reads the build-time SBCL sources from an unprefixed `/usr` path. Each package will fail the same way at its next bump, because the updater copies the newest overlay ebuild as the template.

The node-gyp and claude-agent-acp seed specs currently require the unprefixed defaults (`npm_config_nodedir=/usr`, `/usr/bin/python3`, `CLAUDE_CODE_EXECUTABLE=/opt/bin/claude`), so the overlay fix also needs spec changes.

## What Changes

- Overlay revisions, which the updater then uses as templates:
  - `dev-build/node-gyp-13.1.0-r1`: the wrapper becomes a static `files/` script. The ebuild fills in the launcher path at install time and runs `hprefixify`, so the launcher path and the nodedir and python defaults are under the installed `EPREFIX`.
  - `dev-util/claude-agent-acp-0.114.0-r1`: the same treatment for its default-USE wrapper (adapter entrypoint and `CLAUDE_CODE_EXECUTABLE` default). `dostrip -x` and `QA_PREBUILT` are unchanged.
  - `dev-util/autolith-0.71.1-r2` and `0.72.2-r1`: the build-time SBCL source root and the `SBCL_HOME` defaults use `${BROOT}`.
- A new offline node-gyp smoke check that runs `node-gyp configure` on a minimal addon with the wrapper's variables unset. It proves the nodedir and python defaults in native and prefix runs.
- Run `smoke --type all` for the three packages, then an untargeted `update` with the same exclusions as the 2026-12-11 run, so node-gyp 13.2.0 and the units that cascaded behind it are gated and published.
- Native installs are unchanged: with an empty `EPREFIX`, every installed file is byte-identical. The revisions only follow the overlay's revision-bump rule.

## Non-goals

- The manager coupling that made Rust units (cargo-update, hk, mise, usage) fail with node-gyp's gate error. That is a separate investigation (wiki handoff, section 8.3).
- Other prefix defects in the same handoff: absolute `dosym` (grok-bot-bin, kiro-ide-bin, ralph-tui), the host loader (deno-bin, kiro-cli-bin), `groupadd` (witen-warden-bin), cmake-language-server's `pdm` path, nodejs 26 in prefix, and the codex family.
- `prefixUnsupported` waivers.
- wordcraft and the other craft apps: their `${BROOT}` fonts path already shipped and passes prefix.
- A smoke check for claude-agent-acp's executable default, or any `resume` of the held node-gyp 13.2.0 entry. Its saved patch contains the defect, and the next `update` regenerates it.
- Any change to update planning, template selection or the Npm and Sbcl rewrites.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `dev-build-node-gyp-seed`: the wrapper's launcher path and defaults follow the installed `EPREFIX`.
- `dev-util-claude-agent-acp-seed`: the default-USE wrapper's entrypoint and `CLAUDE_CODE_EXECUTABLE` default follow the installed `EPREFIX`.
- `dev-util-autolith-seed`: build-time SBCL paths come from the build root (`BROOT`), not a literal `/usr`.
- `smoke-checks`: the `dev-build/node-gyp` definition gains an offline `configure` check of the wrapper defaults.

## Impact

- Manager: `src/Smoke/Definitions.hs` (node-gyp definition) and `test/Test/SmokeDefinitions.hs`. No update, planning or CLI behavior changes, and no README or CONTRIBUTING change.
- Overlay (`mndz-overlay`, a separate repo with GPG-signed commits): three package commits that add `files/` wrappers to node-gyp and claude-agent-acp, plus Manifest and md5-cache regeneration.
- The materialize image emerges overlay node-gyp, so the next `update` may rebuild it. Its contents are unchanged, because the image is not a prefix.
- Wiki handoff `package-failure-prefix-smoke-handoff.md`: sections 4.4, 5 and 8.1 get updated with the results.
