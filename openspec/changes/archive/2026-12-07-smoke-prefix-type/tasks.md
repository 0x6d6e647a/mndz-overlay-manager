# Tasks

## 1. Smoke type spine (CLI, planning, labels)

- [x] 1.1 Add `SmokeType` (`Native | Prefix`), with `--type native|prefix|all` (default `all`) and `--reset-prefix-image` on `smoke` (`src/CLI/Parser.hs`). Reject `--reset-prefix-image` with `--type native`. Verify with parser tests for the default, each value, an invalid value (exit `1` before config) and the native+reset rejection.
- [x] 1.2 In `Smoke.Run`, expand each planned item into one run per selected type, native before prefix, with every run of a package sequential. A failed native run must not suppress the prefix run in standalone `smoke`. Verify with unit tests on the expanded order for two lanes × two types, and with keyword skips and planning failures repeated per type.
- [x] 1.3 Insert the `[native]`/`[prefix]` label into `resultLine` and update every existing result-line test and fixture. Verify with `just coverage Smoke` and the scenarios in `specs/smoke-command`.
- [x] 1.4 Update `smoke --help` (`--type`, its default, the prefix description and the multi-hour first build, `--reset-prefix-image`) and `update --help` (both types gate). Verify with help tests that exit `0` without loading config.
- [x] 1.5 Until the prefix image exists, a prefix run fails clearly ("prefix image not implemented") behind a test-only path. Run with `--type native`, the output differs only by the label. Verify with `just check`.

## 2. Config: smoke image refresh interval

- [x] 2.1 Add `smoke-image-refresh-interval` (same duration syntax as `materialize-base-check-interval`, default seven days) to `Config.Types`. Verify with config tests for the default, a valid value and the invalid value `"soon"`.
- [x] 2.2 Add the interval trigger to the native smoke image's ensure in `Smoke.Image`: rebuild when the recorded build time is older than the interval. Verify with tests for reuse within the interval and a rebuild after it, a moved tree alone causing no rebuild, and the existing triggers unchanged.
- [x] 2.3 Document the key in the README configuration section, including its default and what it refreshes. Verify against the `project-docs` delta scenario.

## 3. Prefix data: pin, patches, mirrors

- [x] 3.1 Create `data/prefix/` holding a pin file (upstream commit `ef64407c55c036b31006e725b247da0b4a99291c`, script sha256 `06875ba79bb124f27bc69210397d1b9b0163fe3903b71540a97f4c228b444163`, raw URL template), `patches/0001–0007` copied from `openspec/changes/smoke-prefix-type/spike/patches/`, the static ccache pin (3.7.12, sha256 `a02f4e8360dc6618bc494ca35b0ae21cea080f804a4898eab1ad3fcd108eb400`), and the CentOS/EPEL mirror list. Embed them at compile time. Verify with a test that applies the embedded patches in order to the pinned script and gets sha256 `79edfd0fec9601916e814eb2e7736f320b2b8cda560fefba7ade1959e9bfa22d`. The script comes from a test fixture, so the test needs no network.
- [x] 3.2 Write patch 0008: before stage 3's final `@system` pass, compute the toolchain key (`glibc-<ver>-gcc<major>`), set `PKGDIR` to that subdirectory, and enable `buildpkg` with `--usepkg` for the final `@system` and `@world` passes only, narrowing upstream's `STOP_BOOTSTRAP_AFTER=stage3` buildpkg hook. Give it a root-cause header like 0001–0007. Verify that the series 0001–0008 applies to the pinned script and to f27d934's script, using a test with both fixtures.
- [x] 3.3 Compute the bootstrap identity: generator id, centos:7 digest, commit, script sha, patch-series hash and ccache pin. Verify with a unit test that changing any input changes the identity and that the tree commit does not.

## 4. Prefix image recipe and ensure

- [x] 4.1 Render the builder stage, for the static ccache: install `glibc-static` and the toolchain from the multi-mirror repos, verify the tarball sha256, build with `--with-bundled-zlib LDFLAGS=-static`, and assert the binary is static. Verify with recipe golden tests.
- [x] 4.2 Render the bootstrap recipe (`smoke-prefix-bootstrap:local`):
  - centos:7 by digest, multi-mirror repos, plain gcc, the prefix owner with the operator's uid;
  - fetch the script, check its sha256, apply the patches;
  - in one `RUN`, with cache mounts `mndz-smoke-prefix-build-ccache` and `mndz-smoke-prefix-build-binpkgs` and the tree bound: wrap the host compilers, create the masquerade dirs, run the bootstrap as the owner with `FEATURES=ccache`, `CCACHE_COMPILERCHECK=content` and `CCACHE_MAXSIZE=4G`, then always restore the compilers and delete the ccache dirs and binary;
  - assert `rpm -V gcc gcc-c++` is clean and `glibc-static` is absent;
  - select the `kernel-3.2+` profile explicitly.

  Verify with recipe golden tests covering the trap/cleanup ordering.
- [x] 4.3 Render the refresh recipe (`FROM` the bootstrap image, producing `smoke-prefix:local`): bind the tree, upgrade portage, `emerge -uDN @world`, install `dev-util/ccache` and `sys-process/time` inside the prefix, prune binpkg keys down to the current one plus the most recently used other, and build sccache in the prefix from overlay `HEAD` plus the tree into `$EPREFIX/opt/mndz-compile/bin/` with the rustc wrapper. Verify with recipe golden tests, and check that no tree or overlay remains in the final stage.
- [x] 4.4 Add a prefix sidecar (`smoke/prefix-image.json`, schema version 1) with both image ids, the identities, the toolchain key, the glibc and gcc versions, the tree commit, the sccache version, the bootstrap and refresh times, and the stale-pin state. Keep the last recipes next to it. Verify with encode/decode round-trip tests.
- [x] 4.5 Implement `ensurePrefixImage`:
  - architecture support check (profile in the snapshot tree, plus the centos:7 manifest for the architecture);
  - bootstrap triggers: missing, identity change or reset;
  - refresh triggers: bootstrap rebuilt, interval passed, generator change or sccache version change;
  - a failed refresh keeps the old images and the error suggests `--reset-prefix-image`;
  - remove a replaced image when no container uses it;
  - stage-marker progress and a "this takes hours" warning.

  Verify with unit tests using a fake runner for each trigger, the reset, the unsupported architecture and refresh failure.
- [x] 4.6 Implement the stale-pin check: GitHub commits API with `path=scripts/bootstrap-prefix.sh&per_page=1` through the existing client, the token only when the command has one, interval `materialize-base-check-interval`, stale when the head differs from the pin and is at least 14 days old, a warning repeated from the sidecar each ensure, and on request failure a warning with the check left due. Verify with unit tests on stale, recent, failed and token/no-token cases.
- [x] 4.7 Document in the README: the prefix image, its layers and cost, `--reset-prefix-image`, architectures, the stale-pin warning, and the runtime-table line. Verify against the `project-docs` delta scenarios.

- [x] 4.8 Keep the prefix build caches durably (a finding from 8.1: Docker's default build-cache GC evicts cache mounts within hours).
  - Keep `<cache>/smoke/prefix/caches/{ccache,binpkgs}` and pass it to the bootstrap and refresh builds as the `caches` build context; the drivers seed the cache mounts with `cp -an`.
  - After every bootstrap (also a failed one) and every refresh, export the mounts with a nonce-keyed recipe and `--output type=local`. Replace each part only with a non-empty export; a failed or empty export warns and keeps the previous copy.
  - Document it in the README.
  - The export also refills an entirely empty mount (evicted behind a cached build step) from the durable copy before copying.
  - Verify with recipe tests (seed binds and lines, the export recipe) and ensure tests (saved after both builds, empty export kept, failed export warns).

## 5. Prefix runs

- [x] 5.1 Parameterise `Smoke.Container` by `SmokeType`:
  - image ref and binpkg volume (`mndz-smoke-prefix-binpkgs/<toolchain key>`);
  - shared `mndz-smoke-distfiles`;
  - prefix-owner exec through a prefix-env wrapper;
  - `$EPREFIX/etc/portage` configuration, with repos at `/var/db/repos/{gentoo,mndz}`;
  - the same `SYS_ADMIN`-only create args;
  - required FEATURES `sandbox network-sandbox ipc-sandbox pid-sandbox`.

  Verify with create-args and setup-script golden tests for both types.
- [x] 5.2 Add a prefix sandbox probe (as the owner, in the prefix image) and run one probe per selected type. Verify with probe tests for the denied case naming the prefix type.
- [x] 5.3 Add `EPREFIX` to `CheckCtx` and resolve paths for prefix runs: absolute `filesExist` paths, absolute `argv[0]`, `EPREFIX` exported to `shell`, and the prefix `PATH`. Audit `Smoke.Definitions` for absolute paths inside shell text and convert them to use `$EPREFIX` (for example the autolith bootstrap path). Verify with unit tests for each resolution form, and an audit test that fails on unresolved absolute paths in shell snippets.
- [x] 5.4 Run checks as a separate check user in prefix runs, and create the definition's check groups on the host system when missing. Verify with a setup-script test for the witen-warden group.
- [x] 5.5 Add `sdPrefix :: PrefixSupport` (default supported). An unsupported package produces `skip: prefix unsupported: <reason>` with no container, and an empty reason is rejected at definition load. Verify with unit tests and a definitions test that every unsupported entry has a reason.
- [x] 5.6 Make compile caches per type: volume `mndz-smoke-prefix-compile-cache`, cleanup over both volumes under one budget, reset limited to the selected types, `--no-compile-cache` covering both, the per-package lock keyed by (type, package), and the prefix ccache/sccache paths in the run environment. Verify with the compile-cache tests extended for both types and the per-run report line.
- [x] 5.7 Document the prefix runs in the README: the owner, sandboxes, volumes, EPREFIX-resolved checks and prefix-unsupported declarations. Verify against the `project-docs` delta.

## 6. Update gate with both types

- [x] 6.1 Extend the update prerequisites with the prefix architecture check, and make image ensure cover both images plus a probe per type before the first gate. These run concurrently with phase-1 work, as today. Verify with spine tests for an unsupported architecture before mutation, a cold prefix image built before the first gate, and no checks when nothing needs work.
- [x] 6.2 In `Update.Gate` and the gate run calls, run each planned run native and then prefix. Skip the prefix run when the native run failed (the gate fails). A prefix-unsupported skip passes. Apply this to PV gates, prune gates and re-gates, keeping slots, waits, snapshots and the fetch shim unchanged. Verify with gate tests: native fail, prefix fail, unsupported skip, two ceilings giving four runs, and a prune gate.
- [x] 6.3 Update the README `update` section for both types, native-first ordering and the prerequisites. Verify against the `project-docs` delta scenario.

## 7. Bump harness and contributor docs

- [x] 7.1 Add `scripts/bump-prefix-bootstrap [commit]`, built from `spike/scripts/`:
  - fetch the script and rewrite the pin file (commit and sha256);
  - report each patch as applies, already merged or conflicts;
  - run a validation bootstrap in a throwaway container with caches on;
  - run the verify checks: C++ hello world, interpreter under EPREFIX, glibc version, package count;
  - print stage timings;
  - clean up containers and volumes.

  Verify by running its dry mode, patch-check only, against ef64407 and f27d934.
- [x] 7.2 Document the bump process in CONTRIBUTING: one OpenSpec change per bump, the harness, the agent's review of upstream's diff against each patch header, a single validation run, and where the pin and patches live. Verify against the `project-docs` delta scenario.

## 8. End-to-end validation

- [x] 8.1 Build the prefix image from scratch on amd64 (`smoke --type prefix --reset-prefix-image` with a small package). Record the stage timings in design.md. Verify that the prefix image passes the C++ hello world, its interpreter is under EPREFIX, `rpm -V gcc gcc-c++` is clean, and patch 0008 left only final-toolchain binpkgs under the toolchain key.
- [x] 8.2 Rebuild the refresh layer only (age the sidecar's refresh time) and verify that no bootstrap runs and the image is replaced.
- [x] 8.3 Run `smoke --type all` over the whole inventory. For each prefix failure, fix the harness or the definition when the cause is there, and record the list in design.md. Package defects are left for a follow-up and recorded in the wiki handoff `handoffs/package-failure-prefix-smoke-handoff.md` instead of being declared `PrefixUnsupported` (user decision, 2026-12-04). Verify that the final run has zero prefix failures not explained by that handoff.
- [x] 8.4 Run one `update` with a real unit and check that both types gate and that native-first ordering appears in the logs.
- [x] 8.5 Update the SoT specs: confirm that the change's deltas still match the implementation and that no delta residue ("in this change") would land in the living specs. Then run `openspec validate smoke-prefix-type` and `just check`, and both must pass.

## Workflow follow-up

- Archive the change with its spec sync after review (`/mndz-openspec-finish`).
- After archiving, the first bootstrap bump (ef64407 → f27d934 or later) follows the CONTRIBUTING bump process as its own change.
