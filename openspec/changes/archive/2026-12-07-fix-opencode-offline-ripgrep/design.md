# Design

## Context

See [the proposal](proposal.md) for the failure. These facts shape the approach:

- `update` writes a new PV from the highest non-live ebuild in the overlay. A fix to the current ebuild therefore carries into 2.4.5.
- `overlay-test-use` requires a new `-rN` for a content-only ebuild edit. `overlay-push` makes `update` refuse an overlay that is ahead of its upstream.
- opencode 2.4.5 looks for `rg` on `PATH` first. Without an embedded copy it then tries to download one.
- opencode 2.4.3's `build.ts` only looks for the flags it knows, so it ignores `--skip-ripgrep`.

Planning spikes built 2.4.5 from the retained source with Bun 1.4.4 and no network. With `--bun` and `--skip-ripgrep`, the build succeeded both with and without the web UI.

## Goals / Non-Goals

**Goals:**

- Build opencode offline using a flag upstream supports.
- Gate 2.4.5 on working file search in both smoke types.
- Stop the rewrite from corrupting `--bun` on later bumps.

**Non-Goals:**

- A general parser for shell commands in ebuilds.
- Detecting build scripts that start downloading something new. The smoke gate already catches that.

## Decisions

### Pass `--skip-ripgrep`

Upstream's Nix package uses the same flag and puts `rg` on `PATH`. The alternative was to add the ripgrep archive to `SRC_URI` and place it in `.cache/ripgrep/`. That ships a second ripgrep, needs one archive per architecture, and has to follow upstream's pinned version.

### Ship the fix as `2.4.3-r1`, then let `update` produce 2.4.5

This uses the existing template, publish and gate steps unchanged. Two alternatives were rejected:

- **Write the 2.4.5 ebuild by hand.** Its deps archive was never published, so that would also need a manual release outside the gate.
- **Have the manager insert the flag.** That puts a package-specific build option in Haskell code.

### Skip options in the Bun rewrite

The rewrite accepts `bun` when the preceding character is not alphanumeric or an underscore, so the `-` in `--bun` lets it through. It will also reject a preceding `-`. No `bun` command in an ebuild follows a hyphen directly.

The current tests look for `bun-1.4.2 --bun`, which also matches the corrupted `--bun-1.4.2`. They will compare the full invocation instead.

The rewrite will not convert `--bun-<version>` back to `--bun`, because `2.4.3-r1` corrects the only affected ebuild.

### Search through `opencode api --standalone`

The `search` check creates `needle-file.txt` in its own directory under `/home/smoke` and runs:

```sh
opencode api --standalone get "/api/fs/find?query=needle&location%5Bdirectory%5D=$d"
```

It expects exit status 0 and `"path":"needle-file.txt"` in the output.

- **`--standalone`** uses a private server that ends with the command, so the check has nothing to stop.
- **The explicit location** is needed because a background server searched the home directory rather than the working directory.
- **A directory outside Git** is needed because opencode normally searches a Git repository with a different in-process engine, which would not exercise `rg`.

In the spike this command found the file with `rg` on `PATH`. Without `rg` it returned HTTP 500 and exit status 1. Each run took under half a second and left no server process. 2.4.3 has the same command, flag and endpoint in its source.

Running `rg --version` was rejected because it shows that `rg` is installed, not that opencode finds it.

## Risks / Trade-offs

- **Upstream renames the endpoint or option** → The gate fails with the check's output in its log, and the definition needs an update. The version check still reports separately.
- **The check needs loopback in a container without external network** → The spike had only loopback. Confirm it in the native and prefix smoke containers with the `2.4.3-r1` run, before `update`.
- **The check does not prove that ripgrep is absent from the binary** → An embedded copy would also pass. The offline compile covers this, because the build cannot obtain a copy to embed.
- **A newer opencode version may be released before `update` runs** → `update` picks the version. The flag carries over, and the gate tests whichever version it picks.
- **`2.4.3-r1` causes one rebuild with no functional change** → Run `update` soon after pushing it.

## Migration Plan

1. Land the manager changes with `just check` green.
2. Commit `2.4.3-r1` in the overlay and run both smoke types against it.
3. Push the overlay commit after the operator confirms.
4. Run `update` for `dev-util/opencode` after the operator confirms. It publishes the deps release, commits and pushes 2.4.5, and prunes 2.4.3-r1 when the plan no longer needs it.

If 2.4.5 fails its gate, the unit is held and `2.4.3-r1` stays current. If `2.4.3-r1` itself is faulty, publish a further revision instead of restoring the unrevised file.
