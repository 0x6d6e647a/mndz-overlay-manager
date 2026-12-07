# Proposal

## Why

`smoke` and the `update` gate only test the overlay on a current Gentoo stage3. An ebuild that hardcodes `/usr` paths, or that breaks inside a Gentoo Prefix on an old enterprise host, still passes and gets published. A second smoke type, a RAP Gentoo Prefix on CentOS 7 (host glibc 2.17), catches those failures before publishing. A spike (2026-12-02/03) showed that a pinned and patched `bootstrap-prefix.sh` reliably produces such a prefix in about 3–4 hours, or about 3 hours with a warm compile cache. Without the patches, upstream's script currently fails for Linux RAP.

## What Changes

**Command line**
- `smoke` gains `--type native|prefix|all` (default `all`). The current smoke behavior becomes the `native` type.
- **BREAKING (stdout format):** every result line carries a `[native]` or `[prefix]` label after the atom, for example `dev-util/autolith-0.72.2 [prefix] (dev-lang/rust ~amd64): pass`.
- `smoke` gains `--reset-prefix-image`, which forces a fresh prefix bootstrap.

**Prefix image**
- New image `mndz-overlay-manager/smoke-prefix:local`: centos:7, pinned by digest, with a RAP prefix on the `kernel-3.2+` profile. It has its own sidecar.
  - **Bootstrap layer:** `bootstrap-prefix.sh` is pinned by commit and sha256, and a local patch series is applied. This layer is rebuilt only when its identity changes, when it is missing, or on `--reset-prefix-image`.
  - **Refresh layer:** runs `emerge -uDN @world` against the managed tree and builds sccache.
- CentOS 7 packages come from several archive mirrors per repo, EPEL included.
- The bootstrap uses ccache in every stage, through a static ccache build. The host compilers are wrapped only while the bootstrap step runs and restored in that same step, and no ccache files are left in the image.
- Binary packages are stored per prefix toolchain, split by (glibc version, gcc major), and old splits are pruned. Stage 3 of the bootstrap writes and reuses them only in its final `@system` and `@world` passes.

**Native image**
- New config key `smoke-image-refresh-interval`, default 7 days, for both smoke images. The native image is rebuilt and the prefix refresh layer re-runs once the interval passes.

**Prefix runs**
- Prefix runs use the same container privileges and Portage sandboxes as native runs. Emerge runs as the unprivileged prefix owner.
- Prefix runs have their own binary-package volume and compile cache. The distfiles volume is shared with native runs.
- Check paths in smoke definitions resolve under the prefix's `EPREFIX`.
- A smoke definition can declare a package prefix-unsupported with a reason, which gives `skip: prefix unsupported: <reason>`.

**`update`**
- `update` gates every unit on both types, native first. A prefix run starts only after the matching native run has passed.
- `update` builds the prefix image automatically, as it does the native image.
- A host architecture without a RAP profile and a CentOS 7 image fails `--type prefix`, `--type all` and `update`, naming the architecture.

**Bootstrap pin**
- A stale-pin warning: at most every `materialize-base-check-interval`, the program asks GitHub's commits API whether upstream has moved past the pin and then stayed quiet for 14 days. While the pin is stale, every command that ensures the prefix image warns.
- A contributor harness `scripts/bump-prefix-bootstrap` covers pinning, patch checks, the bootstrap run and verification. Each bump is its own OpenSpec change.

## Non-goals

- Running packages against the host's glibc 2.17 directly (non-RAP prefix). Gentoo's tree no longer supports it.
- A `--type` flag on `update`. Gating stays mandatory for every type.
- Upstreaming the bootstrap patches. They stay local and are re-checked on every bump.
- Prefix hosts other than CentOS 7, and any other host distribution.
- Automatic pin bumps, or a bootstrap triggered automatically by a failed refresh.
- No change to package targets or PV selection: `--type` selects smoke types, never versions.

## Capabilities

### New Capabilities
- `smoke-prefix-image`: The CentOS 7 RAP prefix smoke image covers:
  - the base and mirrors;
  - the pinned, patched bootstrap;
  - the bootstrap compile cache and per-toolchain binary-package store;
  - the refresh layer and the sccache inside the prefix;
  - the sidecar, rebuild triggers and reset;
  - the stale-pin warning.
- `smoke-prefix-environment`: How a prefix run executes:
  - unprivileged prefix owner, required sandboxes, sandbox probe;
  - per-type volumes and compile cache;
  - Portage configuration inside the prefix;
  - checks resolved under `EPREFIX`, check groups;
  - prefix-unsupported declarations.

### Modified Capabilities
- `smoke-command`:
  - adds `--type` and smoke-type planning, ordering and labeled result lines;
  - adds `--reset-prefix-image`;
  - adds the architecture support rule;
  - the preflight covers prefix needs.
- `smoke-image`: the native image also rebuilds when `smoke-image-refresh-interval` has passed since its last build.
- `smoke-environment`: run containers start from the image of their smoke type. The binary-package volume and compile cache are per type, and the sandbox probe runs per selected type.
- `smoke-compile-cache`: the prefix type has its own compile cache volume, with the same per-package isolation, cleanup, reset and opt-out.
- `update-smoke-gate`:
  - gates include prefix runs, a prefix run only after its native run passes;
  - prerequisites include the prefix image and probe;
  - prefix-unsupported skips don't fail the gate;
  - unsupported architectures fail.
- `cli-help`: `smoke --help` documents `--type` and `--reset-prefix-image`. `update --help` says both types gate.
- `project-docs`:
  - README documents the prefix smoke type, its image lifecycle, the refresh interval and the stale-pin warning;
  - CONTRIBUTING documents the bootstrap bump harness and process.

## Impact

- **Code:**
  - `src/Smoke/*`: Recipe, Image, Container, Run, Plan, Check, Definitions, CompileCache, Preflight;
  - `src/Update/Gate.hs` and how it calls smoke runs;
  - `src/CLI/Parser.hs`;
  - `src/Config/Types.hs`, for the new key.
- **New embedded data:** the bootstrap pin (commit and sha256), patches 0001–0008, the static ccache tarball pin, and the CentOS mirror list.
- **Docker:**
  - a new image tag and sidecar `<cache>/mndz/overlay-manager/smoke/prefix-image.json`;
  - new volumes `mndz-smoke-prefix-binpkgs` and `mndz-smoke-prefix-compile-cache`;
  - new BuildKit cache ids for the prefix build;
  - the first prefix image build takes 3–4 hours.
- **External services:** GitHub commits API (unauthenticated in `smoke`, token in `update`); CentOS/EPEL archive mirrors; the ccache source tarball.
- **Run time:** standalone `smoke --type all` and every `update` gate run each ebuild twice. Prefix runs are slower, mostly because nothing comes from a binhost.
- **Contributor tooling:** `scripts/bump-prefix-bootstrap`, the productized spike harness.
