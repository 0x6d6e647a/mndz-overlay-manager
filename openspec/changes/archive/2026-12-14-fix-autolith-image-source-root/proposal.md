# Proposal

## Why

`update` run `20261212T140333-0800-2546553.3141` held `dev-util/autolith` 0.76.0 on its native `~amd64` gate. The failure was in the install phase: `files/validate-install.lisp` only accepts active image manifest version 1. Autolith 0.76.0 bundles a newer `sbcl-generations`, which writes image records at version 2. Each version 2 record stores `:source-root`, the absolute path of the tree the image was built from. When the image is probed, that path must match the root the launcher passes.

The ebuild builds both cores in Portage's `${S}` and installs the tree to `${EPREFIX}/usr/share/autolith`. Accepting version 2 alone would therefore install an active core that fails its own probe. The smoke `active` and `forced-failure` checks would fail, and every interactive launch would end in the Gentoo bootstrap stub.

The same bump also needs `docs/annealing-prompt.org`. `autolith.asd` declares it as a static file and the annealing review reads it at runtime, but the ebuild's three-file docs keep-list deletes it. That keep-list has already caused the 0.67.57 and 0.70.0 failures. Separately, handoff 4.10 is still open: the prefix `clone` check assumes a root-owned tree, so 0.76.0's prefix lane would be held next. The updater copies the newest ebuild as its template and shares `files/` across every retained version, so every fix has to land in a revised template and in version-compatible `files/`.

## What Changes

- Overlay revisions `dev-util/autolith-0.71.1-r3` and `0.72.2-r2`, with identical bodies. The second becomes the template the updater copies for 0.76.0.
  - The active image records the live share root (`${EPREFIX}/usr/share/autolith`), not `${S}`. The record therefore passes its own probe at the installed path, in native and prefix installs.
  - The source payload installs `docs/` exactly as upstream ships it, with no keep-list.
- Shared `files/` changes that keep working for the version 1 images of 0.71.1 and 0.72.2:
  - `validate-install.lisp` no longer pins a manifest version. It boots the staged active core's own probe against the staged tree. It still names a missing manifest input and still checks provenance. It also requires every file component of the `autolith` system in the staged `autolith.asd`, static files included. The recovery checks are unchanged.
  - `installed-check clone` compares the owner of the packaged `.git` with the owner of the installed prefix root, not with uid 0.
- Verify with `smoke --type all autolith` on the revisions, then with a hand-run native smoke of a temporary uncommitted 0.76.0 copy (its deps asset is unpublished, so `smoke` cannot fetch it). Then run `update autolith`, which regenerates 0.76.0 from the revised template, publishes its deps asset, and prunes what the lane plan no longer keeps.
- Native installs keep their layout. The installed differences are the record's `:source-root`, the full `docs/` directory, and the revised check scripts.

## Non-goals

- Manager code: no change to update planning, template selection, the Sbcl rewrite fields, smoke definitions, or the CLI. No README or CONTRIBUTING change.
- Building images at first run or in `pkg_postinst`, or dropping the prebuilt active core. Upstream support for recording an install root stays the upstream follow-up in "Work B".
- The `luciusmagn/autolith` → `lambda-symbolics/autolith` repository rename (HOMEPAGE, `metadata.xml`, update source). The GitHub redirect still works.
- The stale `:core` paths in installed manifests: runtime code does not read them.
- A `resume` of the held 0.76.0 entry. Its saved patch has the old template, and the next `update` regenerates it.
- Other prefix defects (handoffs 4.1, 4.2, 4.5, 4.6), mise's rustc depth-limit failure, and the codex family.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `dev-util-autolith-seed`: the active image records the live share root, so its probe passes where the package is installed. Staged validation relies on the image's own probe and the `autolith.asd` file list instead of a pinned manifest version. The share installs upstream `docs/` whole. The prefix clone check accepts a tree owned by the prefix owner.

## Impact

- Overlay (`mndz-overlay`, a separate repo with GPG-signed commits), all under `dev-util/autolith`:
  - the two renamed ebuilds
  - `files/validate-install.lisp` and `files/installed-check`
  - Manifest and md5-cache regeneration
  - two signed commits, one per revision
- Assets (`mndz-overlay-assets`): `update` publishes the `autolith-0.76.0` release (`autolith-0.76.0-deps.tar.xz`), which is unpublished today.
- Manager: only `openspec/specs/dev-util-autolith-seed/spec.md`, synced at archive. `just check` still gates the change.
- Wiki handoff `package-failure-prefix-smoke-handoff.md`: sections 4.10, 4.11, 5 and 8 get the outcome and run ids.
