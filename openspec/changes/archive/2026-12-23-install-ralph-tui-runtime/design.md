# Design

## Context

See proposal.md for the motivation. These facts shape the approach. They were checked on 2026-12-22 and 2026-12-23 with Bun 1.4.4 and 1.5.0.

- The bundle imports `react`, `@opentui/core` and `@opentui/react` from outside. It looks for `assets/` and `skills/` beside itself, needs a `dist` segment in its path, and reads its version from `package.json` one level up.
- The deps asset is a BunCache tree. The ebuild runs `bun install --cache-dir` and `bun run build` offline.
- `update` reuses the complete release of a version and does not build its assets again. `rebuild` always builds them, and publishes them with the next ebuild revision under a release and file name of their own (`ASSETS_REV`). Neither command deletes or overwrites a complete release.
- `update` treats a `KEYWORDS` mismatch with the policy as needed work. Both commands set `KEYWORDS` from the policy and stop on uncommitted changes in the package directory.
- Smoke gates run on amd64 only.

A spike ran an earlier plan in throwaway clones, with signing, remote checks and publishing disabled. `-r3` passed smoke natively and in a prefix. The second step was then a plain `update` instead of `rebuild`. It built the two-architecture asset, wrote `-r4` and passed both gates. `rebuild` did not exist yet. It has since republished `dev-util/opencode` as 2.6.7-r1, on 2026-12-23.

## Goals / Non-Goals

**Goals:**

- One ebuild body that survives later runs, because `update` and `rebuild` copy it as their template.
- Rebuild the asset of an unchanged version through the gated `rebuild` path.

**Non-Goals:**

- A manager check that an asset covers every keyworded architecture.

## Decisions

### D1. Install layout and module list

Everything goes under `/usr/lib/ralph-tui`, and only the modules the program opened under `strace` are installed. `web-tree-sitter` is included because `@opentui/core` declares it. The spike's install phase, with the final flag name:

```bash
src_install() {
	local dest=/usr/lib/ralph-tui native mod
	case ${ARCH} in
		amd64) native=core-linux-x64 ;;
		arm64) native=core-linux-arm64 ;;
		*) die "no OpenTUI library for ${ARCH}" ;;
	esac
	[[ -f node_modules/@opentui/${native}/libopentui.so ]] ||
		die "OpenTUI library missing: @opentui/${native}"

	insinto "${dest}"
	doins package.json
	use ralph-sounds || rm -r dist/assets/sounds || die
	insinto "${dest}/dist"
	doins -r dist/cli.js dist/assets dist/skills
	for mod in react react-reconciler scheduler web-tree-sitter \
		@opentui/{core,react,${native}}; do
		[[ -d node_modules/${mod} ]] || die "module missing: ${mod}"
		insinto "$(dirname "${dest}/node_modules/${mod}")"
		doins -r "node_modules/${mod}"
	done
	dostrip -x "${dest}/node_modules/@opentui/${native}/libopentui.so"

	newbin - ralph-tui <<-EOF
	#!${EPREFIX}/bin/sh
	exec "${EPREFIX}/usr/bin/bun" "${EPREFIX}${dest}/dist/cli.js" "\$@"
	EOF

	einstalldocs
}
```

With it: `QA_PREBUILT="usr/lib/ralph-tui/node_modules/@opentui/core-linux-*/libopentui.so"`. `src_unpack`, `src_compile`, `src_test` and the Bun dependency stay as they are.

Alternatives:

- All production modules: 209 MB instead of about 25 MB, for files the program never opened.
- InstallTree packaging: forces an exact Bun version pin and saves almost nothing (36.5 MB against 36.6 MB).
- One bundle with everything inside: does not build.

### D2. Launcher without `--no-install`

A shell script, because a symlink to `cli.js` would run `#!/usr/bin/env bun` from `PATH`. With `node_modules` beside the program, Bun does not download a missing module even without the flag. With the flag, a user plugin that relies on Bun's downloads fails.

### D3. Prebuilt library

`libopentui.so` needs no other library and has no interpreter, so it loads in a prefix without patching. It is excluded from stripping so that users run upstream's file.

### D4. License and sound clips

The bundled code is MIT, BSD, ISC and Zlib. `libopentui.so` includes `uucode`, whose Unicode tables are under the Unicode License v3. That gives `LICENSE="MIT BSD ISC Unicode-3.0 ZLIB"`.

The eight clips have no attribution or license upstream and appear to be recordings from a TV show. They go behind `ralph-sounds` with `LICENSE+=" ralph-sounds? ( all-rights-reserved )"` and `RESTRICT+=" ralph-sounds? ( bindist )"`. Gentoo's global `sound` flag was rejected, because desktop profiles enable it and most users would then hit the license block.

### D5. Every CPU in BunCache assets

`bunInstallCache` in `src/Update/Bun/Cache.hs` passes `--os linux --cpu '*'`. The published asset grew from 33.4 MB to 35.6 MB. Its only new files are those of `@opentui/core-linux-arm64`. ralph-tui is the only BunCache package.

The ebuild checks the library for its own architecture (D1). On an arch without one, the build stops instead of installing a broken program.

### D6. Republish with `rebuild`

`rebuild ralph-tui` uses the newest ebuild in the overlay as its template and builds the asset again without looking at the old release. From `-r3` it makes:

- the ebuild `ralph-tui-0.12.0-r4`, with `ASSETS_REV="-r4"` and `${ASSETS_REV}` added to the asset URL and to `src_unpack`;
- the release `ralph-tui-0.12.0-r4`, with the file `ralph-tui-0.12.0-r4-deps.tar.xz`;
- `KEYWORDS="~amd64 ~arm64"`, from the policy.

The new file name has no `DIST` record, so `ebuild … manifest` has no old record to enforce, and the manager needs no change for it. The release `ralph-tui-0.12.0` stays, so `-r3` can be installed the whole time.

Alternative: delete the release and let `update` build it again. This was the plan before `rebuild` existed. The asset can't be downloaded in between, and the manager would first have to learn to replace the old `DIST` record.

### D7. Smoke checks

`skills` and `info` run the commands directly. `tui` runs this script with a 60 s check timeout, and passes when the output contains `drawn` and lacks `Theme loading failed`:

```sh
d="$HOME/ralph-smoke"
rm -rf "$d"
mkdir -p "$d/.config/ralph-tui"
cd "$d"
export HOME="$d" TERM=xterm-256color
printf '[remotes.smoke]\nhost = "127.0.0.1"\nport = 1\ntoken = "smoke"\n' > .config/ralph-tui/remotes.toml
timeout -k 2 20 script -qec 'stty rows 40 cols 120; ralph-tui run --remote-only --theme dracula' out </dev/null >/dev/null 2>&1
if grep -aq 'Getting Started' out; then echo drawn; else tail -c 1500 out; fi
```

The dummy remote lets the interface start without an agent or a project. The program does not exit by itself, so `timeout` ends it and the exit status is ignored. `--version` is not enough: it passes even with a junk `libopentui.so`.

### D8. Two revisions, in one sitting

1. `-r3`: new layout, today's asset, `KEYWORDS="~amd64"`. Smoked, committed and pushed. It comes first because `rebuild` copies and gates the newest committed ebuild (D6).
2. `rebuild ralph-tui`: builds the two-architecture asset, gates `-r4` and publishes.

**No `update` that includes ralph-tui may run between the two steps.** It would reuse the amd64-only asset and still add `~arm64`. Both gates would pass, because they run on amd64. If it happens, `rebuild ralph-tui` repairs it with one more revision.

A single revision was rejected: it means building, testing and uploading the asset by hand.

## Risks / Trade-offs

- [`update` runs between the `-r3` push and `rebuild`] → Run both steps back to back. If it happens anyway, `rebuild` repairs it.
- [Publishing stops after the release `ralph-tui-0.12.0-r4` exists but before the overlay commit] → `-r3` still installs. A second `rebuild` stops, because the release name is taken. Commit from the held entry, or delete the unused `-r4` release after the operator confirms and run `rebuild` again.
- [arm64 users see no installable version until `-r4`] → Accepted. The offline build is already broken for them.
- [arm64 has only been run under emulation] → Repeat the emulated checks with the published asset. If they fail, `~arm64` needs a follow-up, since the policy adds it back on every `update` and `rebuild`.
- [A later release needs a module that is not listed] → The smoke checks run offline and fail in the gate, before publishing. A real agent run, the setup wizard and `listen` were not traced, so a module only they use could be missed.
- [Bundled licenses change with a version bump] → `update` does not check this. Review `LICENSE` when dependencies change.
- [The spike did not use `rebuild`, and had publishing, signing and remote checks disabled] → `rebuild` did all of this for `dev-util/opencode`. That package uses InstallTree, so ralph-tui is the first BunCache package it rebuilds. The gate runs before anything is published.

## Migration Plan

Apply after `fix-prefix-cmake-language-server`. The manager change (D5, D7) must be built and pass its gate before step 2 of D8.

Rollback:

- Before `-r4`: revert the `-r3` commit. The old release is untouched.
- After `-r4`: fix forward with a new revision.
