# Proposal

## Why

The written layout rule for prebuilt packages covers only desktop apps. For everything else, the choice between `/usr` and `/opt` is made by feel, and it was nearly made differently for five packages. The overlay needs one rule that gives one answer for every prebuilt package, and a check that keeps packages on it.

## What Changes

- **One rule decides the layout** of every prebuilt package. Put the program in `/usr/bin` and its other files in its own folder under `/usr/lib` or `/usr/libexec`. If it still starts and finds them, unmodified, install it that way. If not, it is self-contained, and the whole of it goes in `/opt/<name>` with its command in `/usr/bin`.
- **Start scripts get a fixed place.** When a script has to take the command's name, the program goes in the package's own folder.
- **Smoke checks the layout** of every package named `-bin`, natively and in a prefix, with no exceptions. A new prebuilt package gets the check without asking for it. It replaces `grok-bot-bin`'s file check.
- **Contributors find the rule** and its one-time test in `CONTRIBUTING.md`.
- **`kiro-cli-bin`'s description is corrected.** Its `metadata.xml` lists two programs that the package does not install.

No package moves, and no ebuild changes: all nine prebuilt packages follow the rule once `kiro-ide-bin`'s own move is published.

### Non-goals

- Moving `bun-bin`, `claude-code-bin`, `deno-bin`, `grok-build-bin`, `kiro-cli-bin` or `witen-warden-bin` to `/opt`.
- Proving in smoke that software in `/opt` could not run split up. That is tested once, when a package is added.
- Packages not named `-bin` that contain prebuilt parts, such as `codex-acp` and `ralph-tui`.
- Teaching `update` to remove `bun-bin` versions that no package pins.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `prebuilt-package-layout`: the rule that decides between `/usr` and `/opt`, the layout of each current package, and the place of a program behind a start script.
- `smoke-checks`: a `layout` check for every package named `-bin`; `grok-bot-bin` loses its file check.

## Impact

- **Manager:** `src/Smoke/Definitions.hs`, its tests, the README's `smoke` section, and a new section in `CONTRIBUTING.md`.
- **Overlay:** `dev-util/kiro-cli-bin/metadata.xml` only. No revision, Manifest or cache entry changes.
- **`update`:** a new version of a prebuilt package that leaves its layout fails its smoke gate and is not published.
- **Order:** apply this after `fix-kiro-ide-bin` is archived. Both edit the smoke definitions, and the new check fails for Kiro IDE's old location.
