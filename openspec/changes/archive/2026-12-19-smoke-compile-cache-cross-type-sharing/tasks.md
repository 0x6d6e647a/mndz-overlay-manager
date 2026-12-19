# Tasks

## 1. One volume, per-package entries and the layout version

- [x] 1.1 Replace the per-type volume selection in `Smoke.CompileCache` with the single `mndz-smoke-compile-cache` layout (`meta/`, `shared/`, `native/`, `prefix/` per package) and nested `volume-subpath` mount values for native and prefix runs, plus the `meta/` mount at a root-only path. Verify in `Test.SmokeCompileCache` and `Test.SmokeContainer` that each type's `docker create` mounts only its own private part, the shared parts and `meta/`, with parents before nested destinations, and that `--no-compile-cache` adds no cache mount.
- [x] 1.2 Key the planner by package: drop `ceType` and the `ciTypes` partition, protect packages with planned runs, label caches `category/package`, drop the unselected-volume warning reason, and make a reset remove the whole package. Update `Test.SmokeCompileCache` for the delta scenarios: one `dolt` entry protected by `update`, a prefix-only command evicting a package last used by native runs, one re-creation across two types and repeated gates, `--type prefix --reset-compile-cache` clearing both types with its log wording, and unchanged budget arithmetic.
- [x] 1.3 Rewrite the helper's inspect and apply scripts for one volume: mount only `mndz-smoke-compile-cache`; read stamps from `meta/`; measure the whole package directory; create parts with numeric owners (`shared/` and `native/` root:250 2775, `prefix/` owner 2775, `meta/` root 0755); evict by keeping only `meta/` with `.removed`; prune Go, Zig and private prefix sccache files unused for 30 days. Run the scripts against isolated fixture directories, as the existing helper tests do, with native and prefix-only helper images, and check owners, modes and pruning results.
- [x] 1.4 Add the `.layout` check before inspection: convert the earlier layout by emptying the volume, write the version on an empty volume, and fail with a distinct status on an unknown version (the cache turns off and the volume is unchanged). Log the conversion line naming `mndz-smoke-prefix-compile-cache` as removable. Never convert under `--no-compile-cache`, where a reset deletes `<category>/<package>`. Test each case and the log text.
- [x] 1.5 Update the README smoke compile cache section: the single volume and its parts, what each part holds, whole-package resets, the cleanup rules per package, the layout version, the warning not to run older builds against a converted volume, and the retired prefix volume with its removal command. Update the `eclean` paragraph. Verify against the `project-docs` and `smoke-environment` deltas.

## 2. Run mounts, shared results and fallback

- [x] 2.1 Point `cacheStartScript` at the `meta/` mount and keep the bashrc, ccache configuration and Go entry count on unchanged container paths. Verify in `Test.SmokeContainer` that native setup stamps and consumes markers in `meta/` and that build-writable paths never include `meta/`.
- [x] 2.2 In prefix root setup, before the Go baseline count and the start script: copy `$EPREFIX/bin/mount` to a root-only, non-setuid path, idmap-bind the staged shared `go/` and `sccache/` over the run's paths with `b:250:<owner>:1 b:0:0:1` (a plain bind when the owner's uid is 250), and unmount the staging mount. On failure, unwind partial mounts and continue with the private `prefix/go` and `prefix/sccache`. Print the outcome for the run. Verify the generated script and its failure path in `Test.SmokeContainer` and `Test.SmokePrefix`.
- [x] 2.3 Record the first prefix run's outcome in the command's cache state: log the fallback warning once with its cause, skip the bind attempt in later prefix runs, and carry `shared` into the run report. Test one warning across several prefix runs in standalone and gated flows, and confirm that run outcomes are unchanged.
- [x] 2.4 Add `shared` to the `compile-cache` event, and the `category/package` labels to `compile-cache.cleanup`. Verify in `Test.Metrics` against the `run-metrics` delta, then update the README run metrics section to match recorded fixtures.
- [x] 2.5 When `docker create` fails because a cache `volume-subpath` is missing, recreate that package's directories with the helper while holding the package lock, and retry once. Test with a scripted runner that the retry happens once and that a second failure is reported as before.
- [x] 2.6 Document in the README what the shared results need from the host (idmapped mounts on the Docker volume filesystem), the fallback warning, and that runs pass or fail as before. Verify against the `project-docs` delta's fallback scenario.

## 3. Locks across types and cleanup

- [x] 3.1 Use one lock per package (`compile-cache.d/<category>/<package>.lock`) for runs of both types and drop the type word from the waiting message. Test in `Test.SmokeCompileCache` that a native gate and a prefix `smoke` of one package wait for each other, while different packages do not.
- [x] 3.2 Before a reset or inventory removal, have cleanup try the package lock. Defer a busy inventory removal. For a busy reset: leave cache maintenance and its job slot, log the waiting message, block on the package lock, then take the maintenance lock again and inspect and plan again. Test, with concurrent fake lock holders and the update scheduler in `Test.Gate`, that the reset waits without holding a job slot, deletes the cache before its own command's first run of the package, and does not block other commands' cleanups or runs.
- [x] 3.3 Update the README "One run per package cache" paragraph for the cross-type lock and for resets that wait. Verify against the `smoke-compile-cache` delta.

## 4. Prefix compiler flags and the cgo marker

- [x] 4.1 Add `CFLAGS="-O2 -pipe"`, `CXXFLAGS="${CFLAGS}"`, `CPPFLAGS="${CPPFLAGS} -DMNDZ_SMOKE_PREFIX=1"` and `CGO_CPPFLAGS="${CGO_CPPFLAGS} -DMNDZ_SMOKE_PREFIX=1"` to the prefix run's `9000-mndz-smoke.conf`, with and without the compile cache. Verify in `Test.SmokeContainer` for both cache modes and that native runs get none of these lines.
- [x] 4.2 Document in the README prefix section that prefix builds use the profile's flags once, and update the volume bullet (`mndz-smoke-prefix-binpkgs` and the retired `mndz-smoke-prefix-compile-cache`). Verify against the `project-docs` and `smoke-prefix-environment` deltas.

## 5. Integration and gates

- [x] 5.1 Exercise standalone and gated flows across both types with fake runners: one cleanup pass, one lock per package, shared and fallback reporting, conversion on first use, and no regression in reset, opt-out, interruption or cleanup-failure handling. Run focused `just coverage` patterns for `SmokeCompileCache`, `SmokeContainer`, `SmokePrefix`, `Metrics` and `Gate`.
- [x] 5.2 Run `openspec validate smoke-compile-cache-cross-type-sharing --strict` and `just check` (includes `hk check`). Resolve failures and verify the diff contains no generated outputs or weakened analysis settings.

## 6. Acceptance on the real cache (ask the operator before each command that touches the real volumes)

- [x] 6.1 Run the first cache-enabled command with the new build. Verify the conversion log line, then, from a read-only helper mount, the `.layout` file and each part's owners and modes.
- [x] 6.2 Run `smoke dolt` (native then prefix). Verify from the build logs that Go's C flags contain `-DMNDZ_SMOKE_PREFIX=1` in the prefix build after eclass setup, that the prefix run adds only its cgo-related Go entries, and that both runs pass.
- [x] 6.3 Run `smoke usage` and `smoke mise` twice each (native then prefix). Verify prefix sccache hits on the first cycle, and record second-cycle hits and misses for mise under the 4 GiB limit in `design.md`, noting whether a follow-up to raise it is warranted.

## 7. Follow-up outside the repository

- [x] 7.1 Draft (do not file) an upstream Gentoo bug against `bootstrap-prefix.sh`: `CFLAGS="${CFLAGS} -O2 -pipe"` duplicates the amd64 profile's flags. Write it in `computing/projects/mndz-overlay-manager/bugs/gentoo/` of the wiki in the format of the existing drafts there, and verify it compiles.
- [x] 7.2 Final task: after section 6 passes and the operator confirms, delete the old prefix volume with `docker volume rm mndz-smoke-prefix-compile-cache`. Verify `docker volume ls` no longer lists it.

## Workflow follow-up

- At finish, merge the deltas into the living specs: scrub the per-type volume language from `smoke-compile-cache`, `smoke-prefix-environment`, `smoke-environment`, `run-metrics` and `project-docs`, check that retained scenario names still read correctly, validate the merged specs, and archive through OpenSpec.
