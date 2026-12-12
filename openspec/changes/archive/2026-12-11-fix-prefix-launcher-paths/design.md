# Design

## Context

See proposal.md for the motivation. The facts that shape the approach:

- **Template selection.** For a new PV the updater copies the same-PV ebuild if one exists, else the highest non-live overlay ebuild by PV and then revision (`selectHighestNonLive`, `findTemplate`). The Npm and Sbcl rewrites change versions, `SRC_URI` and floors, but leave `src_install` and `inherit` alone. A fixed `-rN` therefore carries into every later bump. `FILESDIR` belongs to the package, survives bumps and prunes, and with the overlay's `thin-manifests` it adds no Manifest entries.
- **How node-gyp 13.1.0 builds its wrapper.** The wrapper is a heredoc: `gyp_rel="${gyp_js#"${ED}"}"` (which drops `EPREFIX`) plus literal `/usr` defaults. claude-agent-acp 0.114.0 writes `entry="${entries[0]#"${ED}"}"` and `CLAUDE_CODE_EXECUTABLE=/opt/bin/claude`. `::gentoo` `dev-util/claude-code` installs `${EPREFIX}/opt/bin/claude`.
- **Image-relative helpers.** `dostrip -x "${claude#"${ED}"}"` and `QA_PREBUILT` take paths relative to `${ED}`: Portage's `estrip` resolves skip paths as `${ED%/}/<path>`. Both are already correct.
- **autolith.** It already writes its runtime wrapper with `${EPREFIX}`. Its build reads `gentoo_src="/usr/$(get_libdir)/sbcl/src"` (line 556) and defaults `SBCL_HOME` to `/usr/$(get_libdir)/sbcl` in `src_prepare`, `src_compile` and `src_test` (lines 79, 565, 756). SBCL is in BDEPEND and runs during the build. 0.71.1-r1 and 0.72.2 both carry these lines, and both stay in the overlay.
- **Smoke harness.** In a prefix run the harness resolves absolute paths in checks under `EPREFIX` and uses the prefix `PATH`. Gentoo nodejs installs `common.gypi` and `config.gypi` under `/usr/include/node`, which `node-gyp configure` needs when nodedir is set.
- **cargo-llvm-cov 0.9.2-r1** is the precedent: a static wrapper in `files/`, copied to `${T}` and run through `hprefixify` (`inherit prefix`).

## Goals / Non-Goals

**Goals:**

- The installed wrappers are correct in a Gentoo Prefix and unchanged natively.
- The fix lives in the ebuilds the updater copies, so the next upstream bump keeps it.
- A smoke check exercises the node-gyp defaults, not just the launcher path.

**Non-Goals:**

- Changing how the updater selects or rewrites templates.
- Making `dev-util/claude-code` itself run in a prefix (its prebuilt binary is a Gentoo concern).
- Absolute `exec node` lookups. The wrappers keep resolving `node` from `PATH`, which is the prefix `PATH` in a prefix.

## Decisions

### D1. Static `files/` wrappers, then `hprefixify`

node-gyp and claude-agent-acp each get a static wrapper in `files/`. It is written with native paths (`/usr/...`, `/opt/bin/claude`) and a placeholder (`@ENTRY@`) for the entrypoint, which npm installs under a lib directory that is only known after install. In `src_install`, the ebuild:

1. copies the wrapper to `${T}`;
2. replaces the placeholder with the entrypoint found under `${ED}`, with `${ED}` stripped (so it has no `EPREFIX` yet);
3. runs `hprefixify` on the copy, which adds `EPREFIX` to every system path once, the entrypoint included;
4. installs it with `newbin`.

**The order is part of the design.** If the entrypoint went in with `EPREFIX` already on it (`${D}`-strip), `hprefixify` would prefix it a second time. A comment at the substitution step says so.

`hprefixify` does nothing without `USE=prefix`, so a native build installs the same bytes as before. It also rewrites the `#!/bin/sh` shebang to `${EPREFIX}/bin/sh` in a prefix, which is correct.

Alternatives considered:
- *Keep the heredoc and expand `${EPREFIX}` in it* (strip `${D}` for the entrypoint). This is the smallest diff, but it keeps the escaped heredoc, and the wrapper can't be read or linted as a file.
- *Write `${EPREFIX}${path#"${ED}"}` in the heredoc.* This gives the same string as `${D}`-stripping. It only changes the spelling.

### D2. Revisions as templates

The revisions are node-gyp `13.1.0-r1`, claude-agent-acp `0.114.0-r1`, and autolith `0.71.1-r2` and `0.72.2-r1`. Each is a rename of the current file plus the edit, with regenerated Manifest and md5-cache, and unchanged `DIST` lines. The updater then builds node-gyp 13.2.0 and later bumps from these. The held 13.2.0 entry is not reused: its `overlay.patch` has the old wrapper.

Alternative: fix the generated 13.2.0 by hand from the held entry. Rejected, because the template would still carry the defect.

### D3. autolith build paths from `${BROOT}`

`gentoo_src` and the three `SBCL_HOME` defaults use `${BROOT}`. The SBCL that runs during the build comes from BDEPEND, so its sources and home are under the build root. The `:=` default form stays, so an `SBCL_HOME` from the environment wins. The installed `dosym -r "/usr/$(get_libdir)/sbcl/src" …` keeps its `${ED}`-relative form, which is already correct. Both retained versions get the change, because `smoke` and every prune gate test all retained versions.

Alternative: `${EPREFIX}` (or `${ESYSROOT}`). These give the same path in a non-cross prefix, but they describe the target system rather than the tool running the build.

### D4. node-gyp `configure` smoke check

A new check named `configure` in the `dev-build/node-gyp` definition, offline, with a 300-second timeout. It:

1. creates a scratch directory with a minimal `binding.gyp` (one target, one empty `.cc` source);
2. runs `env -u npm_config_nodedir -u npm_config_python -u PYTHON node-gyp configure` there;
3. passes when that exits `0` and `build/config.gypi` exists.

With nodedir set, node-gyp reads the headers' `common.gypi` and never downloads. A wrapper that defaults nodedir to the CentOS host's `/usr` fails in prefix, because the host has no `include/node`. It is built from the same smoke helpers as cargo-llvm-cov's `bundled-tools` (`check`, `step`, `shell`, `exitsWith`).

Alternatives considered:
- *`node-gyp rebuild`.* This also compiles, which proves more but needs a C++ toolchain and takes longer. `configure` is enough to exercise both defaults, because gyp runs under the selected Python.
- *Grep the wrapper's text.* Rejected as brittle. It would test how the wrapper is written rather than what it does.

### D5. Verification and commit order

1. The manager's spec and smoke check are written, and `just check` passes.
2. Overlay commits, one per package, signed, in this order: node-gyp, claude-agent-acp, autolith.
3. `smoke --type all` over the three packages, before pushing.
4. Push.
5. An untargeted `update` with the 2026-12-11 exclusions.

node-gyp comes first because its hold caused the cascade. The untargeted `update`, not a targeted one, is what shows the cascaded units being released.

## Risks / Trade-offs

- [`hprefixify` rewrites a path that should stay a host path] → The wrappers contain only system paths meant for the prefix. Review the prefixed output in the prefix smoke `build.log` or the installed file. Keep comments in the `files/` wrappers free of absolute paths.
- [Placeholder substituted after `hprefixify`, or with `EPREFIX` already on it] → A double or missing prefix fails the prefix `version` check straight away. The substitution step carries a comment on the order.
- [autolith fails later in prefix, on something the SBCL-source failure used to hide] → Record it in the wiki handoff as a new section 4 item. Only the paths in this change are in scope.
- [A nodejs-26 `~amd64` prefix lane appears for node-gyp or claude-agent-acp] → It fails on handoff 4.6 (nodejs does not compile in prefix). It does not count against this change; note the lane in the task result.
- [The next `update` rebuilds the materialize image because overlay node-gyp changed] → Expected and one-off. The image is native, so its node-gyp behaves exactly as before.
- [The untargeted `update` still holds units] → Only holds for handoff 4.1, 4.2 and 4.5 are expected. Any other hold is triaged into the handoff, not into this change. (Outcome 2026-12-11: node-gyp 13.2.0 was also held on its nodejs-26 `~amd64` prefix lane, handoff 4.6. The cause turned out to be partly a manager runtime-lane bug. The 14 units that wait on node-gyp stayed held through the 8.3 cascade. The change closed against 4.6.)

## Migration Plan

No migration. Native users rebuild the revisions and get identical files, and prefix users get working wrappers. Rollback is reverting the overlay commits. The manager's smoke check stays valid either way, because it tests behavior that both native and fixed prefix installs have.
