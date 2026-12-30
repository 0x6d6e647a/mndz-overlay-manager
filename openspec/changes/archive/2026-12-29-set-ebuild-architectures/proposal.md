# Proposal

## Why

An ebuild's `KEYWORDS` should name exactly the architectures on which the package can be installed. Nothing checks that. The manager looks only at the runtime package, such as Rust or Python, and takes a prebuilt package's architectures from the ebuild without knowing them. So 22 packages name architectures where a dependency they always need does not exist. For example, every Storytold craft app names `s390` and `sparc`, where Gentoo has no Vulkan loader.

## What Changes

- **One rule for the architectures of every ebuild.** An architecture stays only when everything the ebuild needs with its default USE flags exists there. `outdated`, `update` and `rebuild` apply the rule to the versions that the existing planners choose, so there are still as few ebuilds as possible.
- **A flag that cannot work on an architecture is refused there.** The manager writes the rule into the ebuild, for example `riscv? ( !nvenc )` in `media-video/filmcraft`.
- **The manager knows the architectures of the packages it renames.** The nine prebuilt packages and `dev-lisp/qlot` get a list in their policy. `update` stops when an ebuild has no download for a listed architecture.
- **An architecture change is a new revision**, smoke tested and published like any other. One line says what changes and why: `app-office/gridcraft 0.20.0 -> 0.20.0-r1 (drops s390, sparc: no media-libs/vulkan-loader, sys-apps/xdg-desktop-portal)`.
- **Vendor versions that differ between architectures no longer fail.** The manager uses the newest version that every architecture has, and a warning names each architecture's version.
- **`dev-util/claude-agent-acp` gets `arm64`.** Its `bundled-claude` flag stays amd64 only.

### Non-goals

- One ebuild per architecture, or different versions of a prebuilt package for different architectures.
- arm64 smoke tests. Only amd64 is smoke tested, so the arm64 side of `claude-agent-acp` is published without one.
- `arm64` for `dev-util/codex-acp`. It needs `dev-util/codex`, which is amd64 only.
- Combinations of two or more changed USE flags. Only one flag at a time is checked.
- USE flags that a Gentoo profile forbids on an architecture, and packages that a profile masks.
- Packages that `update` does not manage, account packages and live ebuilds.
- Stable `KEYWORDS`. Every architecture stays in its `~arch` form.

## Capabilities

### New Capabilities

- `ebuild-architectures`: which architectures and per-architecture flag rules an ebuild gets, and how a change to them is published and printed.

### Modified Capabilities

- `runtime-lanes`: a lane needs an architecture that the new rule allows. `claude-agent-acp` plans arm64 too.
- `outdated-command`, `update-command`: an architecture-only change prints its own line instead of one per lane.
- `update-source`, `check-cache`: feeds that differ give the newest common version and a warning, and that result is not stored.
- `update-apply`: the policy entries of four prebuilt packages name their architectures, and Grok Bot's commit comes from the feed that reports the version.
- `storytold-craft-apps`, `media-gfx-photocraft-seed`, `dev-util-autolith-seed`, `dev-util-cargo-llvm-cov-seed`, `dev-util-cargo-outdated-seed`, `dev-util-cargo-update-seed`, `dev-util-cmake-language-server-seed`, `dev-util-codex-as-mcp-seed`: fixed `KEYWORDS` lists follow the new rule.
- `dev-util-claude-agent-acp-seed`: arm64, and the flag rule for `bundled-claude`.
- `gastown-dep-gates`: a new revision of `dev-util/gastown` reads its version gates without a build container.
- `upstream-tag-guard`: a new revision of a published version downloads the source archive that it checks.
- `project-docs`: the README explains the rule, the line and the warning.

## Impact

- **Manager:** a new module for the rule, `src/Update/{Md5Cache,DependText,Types,Hardcoded,Http,Check,CheckCache,EbuildEdit}.hs`, `src/Update/Apply/{Plan,Rebuild,Materialize,GitMv}.hs`, `src/CLI/Results.hs`, their tests, and the README.
- **Overlay:** a hand-made revision of `claude-agent-acp`, then a new revision or version of the 22 packages.
- **First full run:** it smoke tests 22 packages. Their last smoke tests add up to about 50 hours of container time, run side by side. The compile cache shortens that when the source is unchanged. A package that has a new version anyway needs no extra test.
- **Users:** a new revision makes everyone who has the package build it again, although nothing in it changes for them.
- **Later runs:** the rule takes about a second for the whole overlay. A package gets a revision whenever Gentoo adds or removes something it needs on an architecture. Since June, 20 of 102 revisions changed only architectures.
- **Order:** apply this after `remove-leftover-versions`. The two edit different requirements, but share source files and the quality gate.
