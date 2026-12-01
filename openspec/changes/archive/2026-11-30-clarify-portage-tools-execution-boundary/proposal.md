# Proposal

## Why

`portage-tools-container` requires every `ebuild … manifest` and `egencache` invocation to run inside the Portage tools container. `hermetic-asset-materialize` still says both "SHALL remain on the host", and its requirement title "Host keeps publish and Manifest" says the same. README and `project-docs` say the overlay worktree "stays on the host", although the tools container bind-mounts the overlay read-write. Production already routes every Manifest and cache call through the tools session, so the specs and docs disagree with the shipped behavior and with each other.

## What Changes

- Correct `hermetic-asset-materialize`: the host orchestrates (worktrees, launching tool commands, GPG signing, SSH push, GitHub token, release upload), full-path language materialize runs in the materialize container, and Manifest and package cache run in the Portage tools container. Rename the requirement "Host keeps publish and Manifest" to "Host orchestrates publish and Portage tools". Fix the Purpose line.
- Add a requirement to `portage-tools-container` that states the execution boundary and gives one scenario per path: GitMv, reuse, full-path materialize, prune and standalone `gencache`. It cross-references the tools-session identity, mounts, repository configuration, distfiles and tool environment already owned there.
- Clarify in `manager-distfiles` that the host `portageq` probe used by the `eclean` system-DISTDIR guard is optional, and that its absence falls back to the canonical path only.
- Align the public bootstrap requirement in `project-docs` and the matching README text: git operations, credentials and the assets worktree stay on the host; Portage tools run in the tools container against the bind-mounted overlay.
- Add credential-boundary and mount tests in `test/Test/ToolsContainer.hs` (no production code changes).

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `hermetic-asset-materialize`: Purpose, "Full-path materialize runs in Docker", and the renamed "Host orchestrates publish and Portage tools" requirement.
- `portage-tools-container`: new requirement that separates host orchestration from container execution, with one scenario for each Manifest or cache path.
- `manager-distfiles`: the `eclean` system-DISTDIR guard treats host `portageq` as optional.
- `project-docs`: README documentation requirement for where git, credentials and Portage tools run.

## Impact

- Specs: the four capabilities above. `update-command`, `md5-cache` and `gentoo-tree` were audited and need no edits.
- Docs: `README.md` (runtime requirements note and the `update` description).
- Tests: `test/Test/ToolsContainer.hs` only. Source under `src/` and `app/` is unchanged.
- No CLI, configuration or runtime behavior changes.

## Non-goals

- No change to which paths use the tools container or to the container's mounts, image selection or lifetime.
- No removal of the `eclean` host `portageq` probe.
- No edits to `update-command` or `md5-cache` wording.
- No change to PV or package-target selection.
