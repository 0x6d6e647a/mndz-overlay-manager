# Design

## Context

See proposal.md - Why. Current state:

- Each prefix run writes a `make.conf` fragment (`prefixMakeConfLines` in `src/Smoke/Container.hs`) with `FEATURES="${FEATURES} buildpkg sandbox network-sandbox ipc-sandbox pid-sandbox [ccache]"`. That fragment is generated per run and is not part of the prefix image. The RAP bootstrap's own `make.conf` sets `FEATURES="-usersandbox -sandbox"`, so the fragment turns `sandbox` back on on purpose.
- The namespace sandboxes work because both emerge steps run inside a child user namespace (`unshare --user --map-current-user --keep-caps`). The prefix sandbox probe checks network, IPC and PID namespaces only. It does not involve `sandbox`.
- The refresh layer script (`src/Smoke/Prefix/Recipe.hs`) runs `emerge_owner --noreplace dev-util/ccache sys-process/time sys-apps/sandbox sys-apps/util-linux`. `prefixRefreshGeneratorId` is `…-refresh-4`. `sys-apps/portage` already depends on `sys-apps/sandbox` on glibc Linux (`kernel_linux? ( elibc_glibc? ( >=sys-apps/sandbox-2.2 ) )`), so it stays installed either way.
- Evidence:
  - The S1 log survey found 59 prefix runs that printed the warning. It was fatal only in librsvg's configure.
  - S2 (run `20261210T195542-0800-816656.025e`, `cargo-update` with `-sandbox`) built `librsvg-2.62.4::gentoo` with zero warnings, and both lanes passed.

## Goals / Non-Goals

**Goals:**
- Match a stock RAP prefix's `sandbox` setting in prefix runs, without weakening the namespace sandboxes or the probe.
- Keep native runs byte-for-byte unchanged.
- Make the setting independent of whatever the bootstrap's `make.conf` happens to contain.

**Non-Goals:**
- A per-package or per-run switch for `sandbox`.
- Removing `sys-apps/sandbox` from the prefix. Portage depends on it.
- Bootstrap layer changes. The bootstrap generator identity stays the same, so no multi-hour bootstrap runs.

## Decisions

### D1. Write `-sandbox` explicitly in the prefix fragment

The prefix fragment becomes `FEATURES="${FEATURES} buildpkg -sandbox network-sandbox ipc-sandbox pid-sandbox [ccache]"`.

- *Alternative: just drop the word `sandbox`* and inherit the bootstrap's `-sandbox`. Rejected. It depends on a line in an image we generate from an upstream script, and `make.globals` turns `sandbox` on by default, so losing that line would bring back the librsvg failure without anything noticing. S2 tested exactly the explicit form.
- *Alternative: `package.env` `FEATURES=-sandbox` for librsvg only.* Rejected. Real prefix users run without `sandbox` (RAP's default). The warnings affect every host-loader process, so the next package that treats stderr as fatal would need another entry. And the sandbox never applied to host programs anyway.
- *Alternative: an overlay copy of librsvg with `python_fix_shebang meson`, or a bashrc hook.* Rejected. It ships or carries a workaround for a problem the smoke environment created itself. Upstream reports are drafted in the wiki instead.

### D2. Keep the existing assertion that no required sandbox is opted out

`testPrefixSetupScript` currently asserts that none of `-sandbox`, `-network-sandbox`, `-ipc-sandbox`, `-pid-sandbox` appears. It becomes two assertions:
- `-sandbox` is present exactly as written.
- None of `-network-sandbox`, `-ipc-sandbox`, `-pid-sandbox` appears.

This keeps the guard on the sandboxes that are still required. The cache variant's expected `FEATURES` string is updated the same way. Native setup tests stay as they are, which shows native is unchanged.

### D3. Remove `sys-apps/sandbox` from the refresh install line and bump the refresh generator

This was the operator's decision. The line becomes `emerge_owner --noreplace dev-util/ccache sys-process/time sys-apps/util-linux`, and `prefixRefreshGeneratorId` becomes `…-refresh-5`.

- *Why bump:* the generator identity is the refresh layer's recipe fingerprint. A changed recipe without a bump would leave hosts with refresh images their recipe no longer describes.
- *Effect:* Portage still installs `sys-apps/sandbox` through its own dependency. The prefix contents are the same apart from what `@world` would pull in on any refresh.
- *Alternative: leave the line.* No functional difference and no rebuild, but the recipe would keep asking for a tool the runs no longer use.

### D4. No change to the probe, the user namespace wrapper, or gated runs' plumbing

The probe and the `unshare` wrapper exist for the namespace sandboxes, which stay. Gated prefix runs use the same fragment, so `update` picks up the change with no code of its own.

## Risks / Trade-offs

- [A prefix build writes outside its image directory, which `sandbox` would have caught] → Native runs keep `sandbox` on and install the same ebuilds, so a write outside `${D}` is still caught there. The prefix owner is unprivileged and the run's container is discarded, so a stray write cannot reach the operator's system.
- [The first prefix run after upgrading rebuilds the refresh layer (`emerge -uDN @world`, hours)] → The refresh interval triggers the same rebuild routinely. The README already documents refresh timing. The first verification run absorbs it.
- [A package passes prefix smoke but fails for a prefix user who turned `sandbox` on] → Those users are outside RAP's default. The upstream drafts (Gentoo librsvg shebang fix, GNOME stderr check) cover the known case.
- [The `-sandbox` token in the fragment hides a future upstream change that makes the sandbox work for host programs] → None is expected. Revisit if Gentoo changes how `LD_PRELOAD` is set.

## Migration Plan

1. Ship the code, spec and docs.
2. The next prefix `smoke` or `update` rebuilds the refresh layer once (D3). No operator action is needed. `--reset-prefix-image` is not needed.
3. Verify:
   - Run `smoke --type prefix cargo-update`. Both lanes should pass, with `librsvg-2.62.4::gentoo`, zero `libsandbox.so` warnings, and the refresh rebuilt as `-refresh-5`.
   - Then run a full `update --exclude 'openspec rulesync'`. Record the units still held in the handoff, as evidence for a separate decision on waivers.
4. Rollback: revert the commit. The generator identity changes back, so the next run rebuilds the refresh layer again.

## Verification Results

- 4.1 (run `20261210T202514-0800-906855.e31e`, `smoke --type prefix cargo-update`): the refresh layer was rebuilt and recorded as `mndz-overlay-manager-smoke-prefix-refresh-5` in `prefix-image.json` (image created 2026-12-10 20:34). Both lanes (`plain`, `tilde`) passed. `gnome-base/librsvg-2.62.4::gentoo` was emerged in both lanes. It came from the binary package the S2 spike built under the same `-sandbox` configuration, so this run did not reconfigure it from source. The run's logs contain zero `libsandbox.so` lines.
- 4.2 (run `20261211T131853-0800-1221445.749b`, `update --exclude 'codex codex-acp codex-as-mcp openspec rulesync'`): the codex packages were also excluded because of a separate pycargoebuild issue. The run completed in 18m43s and exited `1` because units were held. One unit landed: `dev-util/grok-build-bin` 1.0.104 -> 1.0.106. The run's logs contain zero `libsandbox.so` lines. Every native lane passed. Held units with their first failing prefix stage:

  | Unit | First failing prefix stage | Cause |
  |------|----------------------------|-------|
  | `dev-lang/deno-bin-2.9.9` | check version | host-glibc binary: needs `GLIBC_2.27`, CentOS 7 has 2.17 |
  | `dev-util/kiro-cli-bin-3.10.2` | check version | host-glibc binary: needs `GLIBC_2.34` |
  | `dev-util/kiro-ide-bin-1.7.2` | check version | `kiro` not on the prefix `PATH` (exit 127) |
  | `dev-util/grok-bot-bin-1.11.1` | check files | `/home/prefix/gentoo/usr/bin/grok-bot` missing |
  | `net-analyzer/witen-warden-bin-0.1.70` | build (setup phase) | `failed to create group witen-warden` |
  | `dev-build/node-gyp-13.2.0` (plain lane) | check version | launcher points at unprefixed `/usr/lib64/node_modules/node-gyp/bin/node-gyp.js` (`MODULE_NOT_FOUND`) |

  Fourteen more units failed with node-gyp's gate error and node-gyp's held entry. None of them ran a smoke gate or got a held entry of its own: `app-office/wordcraft`, `dev-db/dolt`, `dev-util/autolith`, `dev-util/beads`, `dev-util/cargo-update`, `dev-util/claude-agent-acp`, `dev-util/crush`, `dev-util/hk`, `dev-util/mise`, `dev-util/opencode`, `dev-util/usage`, `media-gfx/photocraft`, `media-gfx/vectorcraft`, `media-video/filmcraft`. The run left no unit held on librsvg's configure.
