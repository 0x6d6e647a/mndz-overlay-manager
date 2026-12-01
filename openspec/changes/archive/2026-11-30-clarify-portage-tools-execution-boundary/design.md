# Design

## Context

Production builds one `ToolsSession` per command run and passes it to two runners. `productionEbuildRunner` is wired at `app/Main.hs:621`, `productionEgencacheRunner` at `app/Main.hs:622`, and standalone `gencache` builds its own session at `app/Main.hs:1213-1219`. GitMv (`Apply/GitMv.hs`), reuse, full-path and prune (`Apply/Materialize.hs`), and the signed-commit path (`Apply/Commit.hs`) reach Portage tools only through `aeEbuildRunner` and `aeEgencacheRunner`. No source path runs `ebuild` or `egencache` on the host, so the conflict is in prose only. See proposal.md for the stale wording.

The tools container binds the managed tree read-only, and the overlay and manager distfiles read-write at their host paths. `toolsEnv` drops `secretMaterializeEnvKeys` and every `SSH_`-prefixed variable. The assets worktree is never mounted.

The `eclean` system-DISTDIR guard (`Distfiles.hs:98`) runs host `portageq envvar DISTDIR` best-effort. A failure already falls back to `/var/cache/distfiles`.

## Goals / Non-Goals

**Goals:**

- One consistent statement of the boundary: the host orchestrates, the tools container executes Manifest and cache, the materialize container executes full-path language work, and smoke keeps its own environment.
- A path-by-path statement that is testable for GitMv, reuse, full-path, prune and standalone `gencache`.
- A tested credential boundary and a tested DISTDIR-less gencache mount.

**Non-Goals:**

- No change to production wiring, container lifecycle, mounts or image selection.
- No removal of the `eclean` host `portageq` probe.
- No edits to `update-command`, `md5-cache` or `gentoo-tree`: their wording was audited and does not read as host execution.

## Decisions

**Own the path matrix in `portage-tools-container`.** One new requirement there carries a scenario per path, and other specs cross-reference it. Alternative: repeat the matrix in `hermetic-asset-materialize` and `update-command`. Rejected: three copies drift, and `portage-tools-container` already owns session identity, mounts and environment.

**Rename the requirement rather than only fixing its body.** A RENAMED entry plus a MODIFIED entry under the new title in the `hermetic-asset-materialize` delta. Alternative: keep the title "Host keeps publish and Manifest". Rejected: the title would keep contradicting the contract. Other specs do not reference that title by name, so the rename is safe.

**State the bind-mount instead of "worktrees stay on the host".** The new wording says git operations, credentials and the assets worktree stay on the host, and that Portage tools see the overlay through a bind-mount. This is observable behavior, since the tools container can write the overlay. Alternative: drop the worktree mention. Rejected: it loses the statement that the container writes the overlay.

**Keep the `eclean` probe and make its optionality explicit.** The probe protects operators with a custom system DISTDIR. Alternative: remove it. Rejected: that is a behavior change outside this change's scope.

**Tests assert absence by input, not by argv text.** The existing "no secrets" check on `toolsCreateArgs` passes vacuously because no secret is ever in that argv. The new test feeds every key of `secretMaterializeEnvKeys` plus an `SSH_`-prefixed key through `toolsExecArgs` and asserts none appears. A second test creates a session with `tccDistDir = Nothing` and asserts there is no distfiles mount and the overlay and tree mounts remain.

**Edit the `hermetic-asset-materialize` Purpose in the main spec directly.** A delta cannot change a Purpose. It is edited together with the merge, and the Purpose line is rewritten to name the tools container.

## Risks / Trade-offs

- [The `hermetic-asset-materialize` and `project-docs` MODIFIED blocks exceed 500 characters and raise `--strict` warnings] → Both blocks were already long. Splitting them is outside scope, so only the changed sentences differ from the originals.
- [README and `project-docs` drift again] → They change in the same change, as `AGENTS.md` requires.
- [The new scenarios restate behavior covered by existing tests] → Each scenario maps to an existing or new `ToolsContainer` test, listed in tasks.md.
