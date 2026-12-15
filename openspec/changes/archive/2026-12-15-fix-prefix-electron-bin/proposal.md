# Proposal

## Why

`update` holds `dev-util/grok-bot-bin` 1.11.1 and `dev-util/kiro-ide-bin` 1.7.25 because their prefix gates fail. Run `20261213T110727-0800-317067.5052` shows the failures: `missing /home/prefix/gentoo/usr/bin/grok-bot`, and for kiro `exec: kiro: not found`. Both ebuilds `dosym` an absolute target outside `EPREFIX`. Spikes S1 and S2 of 2026-12-14 (wiki handoff `package-failure-prefix-smoke-handoff.md`, section 4.2.1) show what comes next:

- With the symlink fixed, both Electron binaries still run on the CentOS host loader (glibc 2.17), which cannot load them.
- grok-bot-bin's only check (`files`) passes anyway, so a symlink-only fix would publish a binary that cannot start.
- In a prefix, Kiro reads its hardcoded `/etc/kiro/policy.json`, so the package's `UpdateMode none` has no effect there.
- Electron's bundled fontconfig reads the host's `/etc/fonts`, not the prefix's.

The updater copies the newest overlay ebuild as the template for the next PV. The fixes therefore have to go into overlay revisions, and the two seed specs, which require plain symlinks, have to change with them.

## What Changes

- Overlay revisions, which the updater then uses as templates: `dev-util/grok-bot-bin-1.6.0-r1` and `dev-util/kiro-ide-bin-1.6.8-r1`.
  - **Command link.** `/usr/bin/grok-bot` and `/usr/bin/kiro` become relative symlinks natively. In a prefix they become wrappers that put `${EPREFIX}/etc/fonts` first in `FONTCONFIG_PATH` and `exec` the real launcher.
  - **Loader.** In a prefix, every ELF executable in the installed tree that names an interpreter, except `chrome-sandbox`, is switched to the prefix's loader with patchelf (`BDEPEND="prefix? ( dev-util/patchelf )"`).
  - **kiro policy path.** In every build, the ebuild stops unless Kiro's two JavaScript files that hardcode the policy path each contain it exactly once. In a prefix, it rewrites that path to the policy file under `EPREFIX`.
  - **kiro desktop entry.** It runs `${EPREFIX}/usr/bin/kiro`.
  - **grok-bot packaging fixes.** `QA_PREBUILT` stops breaking Portage's QA regexes, and the AppArmor attachment follows `EPREFIX`.
  - **Native installs.** Unchanged except for the relative symlinks, the `QA_PREBUILT` fix, and the kiro policy guard.
- New smoke checks:
  - grok-bot-bin `loads`: the binary's own loader resolves every library and symbol version.
  - kiro-ide-bin `policy`: traced with strace, `kiro --list-extensions` opens the installed policy file and nothing under the host's `/etc/kiro` except the out-of-scope `managed-settings.json`. strace is installed as an extra atom.
  - `fonts` for both packages: a headless start gets past font setup without a fontconfig error.
- Run `smoke --type all` for both packages, push, then a targeted `update grok-bot-bin kiro-ide-bin`. That `update` regenerates 1.11.1 and 1.7.25 from the `-r1` templates, gates them and publishes them. The held 2026-12-13 entries are not resumed, because their patches contain the defect.

## Non-goals

- `dev-lang/deno-bin` and `dev-util/kiro-cli-bin` (handoff 4.1). The loader fix here is the pattern they will reuse later. It is not applied to them.
- ralph-tui's absolute `dosym` (handoff 4.2, folded into DR-4), witen-warden-bin's `groupadd` (4.5), and nodejs 26 in prefix (4.6).
- `/etc/kiro/managed-settings.json`. Kiro hardcodes it too, in a checksummed file, but the package does not install it.
- A shared overlay eclass for the loader fix, `prefixUnsupported` waivers, and prefix-only fixes for the GUI beyond fonts (the session bus, the setuid helper).
- Any change to update planning, template selection, the GitMv rewrite, or the smoke harness and its check language.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `dev-util-grok-bot-bin-seed`: the command link is a relative symlink natively and a fontconfig wrapper in a prefix. In a prefix, the binaries use the prefix loader. The AppArmor attachment follows `EPREFIX`. `QA_PREBUILT` covers the tree as a valid pattern.
- `dev-util-kiro-ide-bin-seed`: the same command-link and loader rules. The desktop entry runs the command under `EPREFIX`. The policy requirement now says Kiro reads the installed policy file, guarded in every build and rewritten in a prefix.
- `smoke-checks`: grok-bot-bin gains `loads` and `fonts` checks, and kiro-ide-bin gains `policy` and `fonts` checks.

## Impact

- Manager: `src/Smoke/Definitions.hs` (the grok-bot-bin and kiro-ide-bin definitions, plus strace as an extra atom for kiro-ide-bin) and `test/Test/SmokeDefinitions.hs`. No change to update, planning, the CLI, README, or CONTRIBUTING.
- Overlay (`mndz-overlay`, a separate repo with GPG-signed commits): two package commits with regenerated Manifest and md5-cache.
- Smoke cost: each kiro-ide-bin run also installs `dev-debug/strace`; in a prefix it is built once and then comes from the binpkg volume. Each package gets one or two extra headless Electron starts.
- Wiki handoff `package-failure-prefix-smoke-handoff.md`: sections 4.2, 4.1, 5 and 8 get the results.
