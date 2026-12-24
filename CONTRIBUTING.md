# Contributing

How to develop and contribute to **mndz-overlay-manager**.

For product usage (build, run, configuration), see **[README.md](README.md)**.  
AI coding agents should also read **[AGENTS.md](AGENTS.md)**.

## Rules and standards

1. **Do not skip quality gates.** Commits and “done” work must pass `just check` (which runs `hk check`, the same pipeline as pre-commit).
2. **Tools are project-local only.** Hooks use `.tools/bin/*`, never ambient `ormolu` / `hlint` / `stan` / `weeder` on `PATH`.
3. **Strict bootstrap.** If a tool is missing, hooks **fail** and instruct you to run `./scripts/install-dev-tools`. Hooks do not auto-install and do not fall back to global binaries.
4. **Keep tool pins in sync** when changing versions: `cabal.project` **and** `scripts/install-dev-tools`.
5. **Do not commit** `.tools/`, `.hie/`, `coverage/`, `dist/`, or `dist-newstyle/`.
6. **Do not** add mise/pre-commit/lefthook as a parallel tool path without a design change.
7. **Do not** `cabal install` quality tools into `~/.local/bin` for “convenience” in this repo’s workflow.
8. **Do not** disable pre-commit (`--no-verify`) to land work that fails gates.
9. **Do not** lower `cabal-version` or drop HIE flags just to silence tools.
10. Prefer fixing code over broadening `.config/stan.toml` / `.config/weeder.toml` without justification. Do not leave scaffold or unused exports that weeder will flag without updating `.config/weeder.toml` deliberately.
11. **Fix compiler warnings, do not suppress them.** See [Compiler warnings](#compiler-warnings).

### Tool pins

Versions are listed in:

- `cabal.project` (`constraints:`)
- `scripts/install-dev-tools` (`CONSTRAINTS` array)

**Keep those two in sync** when bumping tools.

Current pins (verified on GHC 9.10.3): ormolu `0.8.1.1`, hlint `3.10`, stan `0.2.1.0`, weeder `2.10.0`.

### Config files that define the pipeline

| File | Role |
|------|------|
| `.config/hk.pkl` | Hook steps and ordering |
| `justfile` | Recipes for build, test, run, coverage, and `just check` |
| `scripts/with-flavor` | Per-flavor build directory and Cabal flags |
| `cabal.project` | Package root, tool version constraints, multi-core build defaults |
| `scripts/install-dev-tools` | Installs tools; pins must match `cabal.project` |
| `.config/weeder.toml` | Dead-code roots / root-modules |
| `.config/stan.toml` | Stan include/exclude baseline |
| `.config/hlint.yaml` | Rejects per-file compiler options; hlint's default hints stay on |
| `mndz-overlay-manager.cabal` | Components; the enabled warnings and `-fwrite-ide-info` in `common warnings` |

### Multi-core Cabal builds

Project Cabal builds default to **all host logical CPUs** and the **GHC jobserver semaphore**:

- `cabal.project` sets `jobs: $ncpus` and `semaphore: True` (package-level jobs + coordinated module-level parallelism).
- `$ncpus` is a Cabal token expanded on the machine that runs the build (laptops and high core-count hosts share the same file).
- Just recipes call Cabal through `scripts/with-flavor`, which does not pass `--ignore-project`, so `just build`, `just test`, `just check`, and the other build recipes inherit these settings.

**Job cap:** put a persistent override in gitignored `cabal.project.local` (for example `jobs: 8`). Just build recipes do not accept extra Cabal flags, so there is no per-invocation `-j` on `just build` or `just test`. The quality gate sees the same cap.

**`./scripts/install-dev-tools`** uses `--ignore-project`, so it does **not** read `cabal.project` or `cabal.project.local`. The script passes `-j --semaphore` explicitly so tool installs still use host-CPU parallelism.

### Build flavors

Each flavor has its own build directory, so switching flavors does not rebuild the others. Flags are fixed in `scripts/with-flavor`.

| Flavor | Directory | What it is | Recipes |
|--------|-----------|------------|---------|
| dev | `dist/dev` | `-O0`, debug info, stack provenance (`-finfo-table-map`, `-fdistinct-constructor-tables`). Prints compiler warnings | `just build`, `just test`, `just run` |
| release | `dist/release` | Cabal's default optimization (level 1), no dev debug flags. Fails on any compiler warning | `just build-release`, `just test-release`, `just run-release` |
| coverage-dev | `dist/coverage-dev` | Dev flags plus coverage instrumentation | `just coverage`, and the coverage step of `just check` |
| coverage-release | `dist/coverage-release` | Release optimization plus coverage instrumentation | `just coverage-release` (not part of the gate) |

Stan and weeder read HIE collected from the release build into `dist/release/hie/{lib,exe,test}/`. Coverage builds do not write that tree. There is no `-O2` flavor and no per-command recipe for work commands (`outdated`, `update`, and the others are arguments to `just run`).

### Compiler warnings

Every build of the **release** flavor fails on any compiler warning, deprecations included. The build step of `just check` and pre-commit is a release build. The dev and coverage flavors print warnings and go on, so a half-finished edit still runs its tests.

| Source | Warnings | Where they are set |
|--------|----------|--------------------|
| Library, executable, and tests | `-Wall`, `-Wcompat`, `-Wredundant-constraints`, `-Wunused-packages`, `-Wincomplete-record-selectors` | `common warnings` in the `.cabal` file |
| C that `hsc2hs` generates for `.hsc` modules | `-Wall -Wextra` | `cc-options` of the library |
| C that GHC generates for `capi` imports | gcc's defaults, such as a deprecated function or a discarded `const` | built in |

- **Fix the code. Do not suppress the warning**, neither in a source file nor in the `.cabal` file or `scripts/with-flavor`. hlint rejects every `OPTIONS_GHC` pragma, but it cannot see those two files and does not read `.hsc` modules.
- `just build-release` reproduces a failure of the build step.
- After changing the enabled warnings, run `just clean release` before you trust the next release build. The compiler reports a warning only while it compiles a module, so modules that are already built are not checked again.
- Build in `dist/release` only through `scripts/with-flavor` or the release recipes. A build there without the strict flags saves modules with warnings that later builds skip.

### Cleaning build outputs

`just clean` defaults to `dev`. Pass `dev`, `release`, `coverage-dev`, or `coverage-release` to remove only that flavor's `dist/<flavor>/` tree. Cleaning `release` also removes its collected HIE. Either coverage flavor can be cleaned independently while preserving the shared reports in `coverage/`.

`just clean all` recursively removes the entire `dist/` and `coverage/` directories, including custom builds and stale entries. Treat `dist/` as disposable and move anything you want to keep outside the cleanup paths before running `just clean all`. Every `just clean` invocation preserves direct Cabal builds in `dist-newstyle/`.

### Build identity

Binaries embed a build identity that run metrics write into each run header (`build` in `run_start`):

- **Flavor.** `scripts/with-flavor` passes `-DMNDZ_FLAVOR_<NAME>` (`DEV`, `RELEASE`, `COVERAGE_DEV`, `COVERAGE_RELEASE`) to every component. `Build.Info` is the only module that uses CPP; it maps the define to `dev`, `release`, `coverage-dev`, or `coverage-release`. A plain `cabal build` outside `with-flavor` records `unknown`.
- **Git revision and dirty flag.** `Build.GitRev` is a Template Haskell splice that runs `git rev-parse HEAD` and `git status --porcelain --untracked-files=no` when `Build.Info` compiles. It tracks `.git/HEAD`, the current ref, and `.git/index`, so a new commit or staging change recompiles it. Builds without git or `.git` record `unknown` and not dirty.
- **Staleness.** The revision is captured at compile time. Editing tracked files without touching the index, or a build Cabal reports as up to date, can leave `git_rev` and `git_dirty` describing an older state than the binary's sources.
- **Ground truth.** Each run header also records `exe_sha256`, the SHA-256 of the running executable. Two runs with the same `git_rev` but different `exe_sha256` came from different binaries; trust the hash.

### Calling C from Haskell

The repository has no C sources. Haskell code calls C functions directly, and what is on the C side decides the kind of binding:

| C side | Binding | Example |
|--------|---------|---------|
| Function with fixed arguments | `foreign import ccall` | `getpriority` in `src/Process/Priority/Apply.hs` |
| Function with variable arguments, such as `ioctl`, `prctl` or `syscall` | `foreign import capi` | `ioctl` in `src/Update/GpgAgent.hs` |
| Constant | `foreign import capi unsafe "header.h value NAME"`, or `#{const NAME}` where the module is already `.hsc` | `TIOCGDEV` in `src/Update/GpgAgent.hs` |
| Struct | A small `.hsc` module that reads the size and field offsets from the header and holds only the bindings | `src/Metrics/Rusage.hsc` |

- Take a constant that a C header defines from that header. Do not type its number in: some differ between architectures.
- Mark a call that returns at once `unsafe`, and every `value` import too. Never mark a call that can block `unsafe`.
- No compiler check reports an integer of the wrong width, so test the values and not only that the call succeeds.
- hlint and ormolu do not read `.hsc` files. Keep logic out of them.

Adding a C source needs a recorded design decision that says why a Haskell binding is not enough. A directory added for C sources must also go into `workspaceCacheInputs` in `.config/hk.pkl`, next to its `c-sources` entry in the `.cabal` file. Otherwise editing the C file does not rerun the quality steps.

## Developer onboarding

### Prerequisites

| Tool | Notes |
|------|--------|
| [GHC](https://www.haskell.org/ghc/) + [cabal-install](https://www.haskell.org/cabal/) | Project targets GHC **9.10.x** (see `ghc --version`) |
| [just](https://just.systems/) **1.55 or newer** | Task runner for build, test, run, coverage, and `just check`. System install; `./scripts/install-dev-tools` does not install it |
| [hk](https://hk.jdx.dev/) **2.15.0 or newer** | System-managed Git hook runner with bundled Pkl modules |
| Network | First-time tool install pulls from Hackage |

Optional: [GHCup](https://www.haskell.org/ghcup/) to install GHC and Cabal.

Quality tools are **not** on your global PATH for hooks. They live under **`.tools/bin`**, installed via Cabal.

### 1. Install project quality tools and git hooks

From the repository root:

```bash
just init
```

`just init` runs `./scripts/install-dev-tools`, then `hk install`. Install `just` and HK before running it. To build the manager afterward, run `just build`.

`./scripts/install-dev-tools` installs pinned versions of **ormolu**, **hlint**, **stan**, and **weeder** into `.tools/bin`.

- First run can take several minutes (`ghc-lib-parser` and friends are large); the script enables multi-core Cabal builds (`-j --semaphore`).
- The script sets `TMPDIR=.tools/tmp` so builds do not fill a small `/tmp` tmpfs.
- Re-run after changing version pins in `cabal.project` / `scripts/install-dev-tools`.
- If install fails with disk/tmp errors: ensure home disk has free space; do not rely on a 1G tmpfs `/tmp` for `ghc-lib-parser` builds.
- If install OOMs on a high core-count machine, cap jobs for that run (edit the script temporarily or set a lower concurrency in your user Cabal config).

`hk install --global` is hk’s machine-wide setup. With a global install, HK picks up this repository's `.config/hk.pkl`.

### 2. Confirm the pipeline

```bash
just check
```

All steps must pass before you commit. Pre-commit runs the same gates check-only. It does not format or restage files, so run `just format` and stage the result before you commit. It stashes unstaged hunks first, so it checks exactly what is being committed, and restores them afterwards without staging them. A commit made right after a green `just check` reuses that run's results (see [Reused results](#reused-results)).

### Building and running the program

See **[README.md](README.md)** for commands, configuration, and how to build and run the CLI (without the quality-tool bootstrap above).

## Workflows

### Full quality pipeline (blocking)

Same order as `.config/hk.pkl` / pre-commit:

| # | Step | Role / command |
|---|------|----------------|
| 0 | Preflight | `.tools/bin/{ormolu,hlint,stan,weeder}` must be executable |
| 1 | Format | `.tools/bin/ormolu --mode check` (verification only; `--mode inplace` runs only from `just format`) |
| 2 | Build (HIE) | `scripts/with-flavor release -- build all` — non-coverage release flavor (`dist/release`). Fails on any [compiler warning](#compiler-warnings). Collects HIE into `dist/release/hie/{lib,exe,test}/` |
| 3 | Coverage tests + reports | `./scripts/coverage` — debug coverage flavor `coverage-dev` (Overall, then Unit, then Integration) and HPC reports |
| 4 | Lint | `.tools/bin/hlint --hint=.config/hlint.yaml` on `*.hs`: the default hints, plus no `OPTIONS_GHC` pragmas |
| 5 | Stan | `.tools/bin/stan --config-file=.config/stan.toml --hiedir=dist/release/hie/lib` |
| 6 | Weeder | `.tools/bin/weeder --config=.config/weeder.toml --hie-directory=dist/release/hie/lib --hie-directory=dist/release/hie/exe --hie-directory=dist/release/hie/test` |

Coverage is the **blocking test gate**, and that gate builds the **coverage-dev** flavor (unoptimized, with debug info and stack provenance). There is no separate uninstrumented `cabal test all` in the hook path. Stan and weeder always consume HIE from the release build (step 2), not from a coverage build. `just coverage-release` is not a pipeline step.

A failure of that gate is the `coverage-dev` binary. Rerun one test on the same flavor with `just coverage <pattern>`. For a runtime stack dump, pass `+RTS -xc` to that flavor:

```bash
./scripts/with-flavor coverage-dev -- test all --test-options='-p Overlay +RTS -xc'
```

Every test is bounded by a **60 s per-test timeout** by default, so a test that never finishes fails the gate instead of stalling it. The failure reads `Timed out after 60s`, names the test, and prints a `-p` pattern to rerun it. The bound comes from the test binary, so it applies to all three coverage runs and to `just test`. To change it for one run, set `TASTY_TIMEOUT=<value>` (for example `TASTY_TIMEOUT=5m`) or pass `--test-options='--timeout=<value>'`; an explicit value replaces the default.

`+RTS -xc` is not a default runtime flag. It needs the debug info and stack-provenance options coverage-dev already sets. Gate HPC percentages are from this unoptimized build; numeric floors are not enforced, and `just coverage-release` regenerates an optimized report when you want one.

**Phase 1:** the coverage step fails only if instrumented tests fail or required reports cannot be produced. **Numeric coverage floors / ratchet baselines are not enforced yet** (measure first; floors are a follow-up once summary numbers exist).

#### Reused results

Every step except the preflight uses hk's step result cache. A step whose inputs are byte-identical to a run where it passed shows `(passed before, unchanged)` and doesn't rerun. This applies to `just check` and pre-commit alike, so a commit made right after a green `just check` takes seconds. A step that failed always reruns, and the preflight runs every time.

| Steps | Inputs (cache key) |
|-------|--------------------|
| ormolu | every `**/*.hs` file, plus the tool pins `scripts/install-dev-tools` and `cabal.project` |
| hlint | the same files, plus `.config/hlint.yaml` |
| build, coverage, stan, weeder | every file under `app/`, `src/`, `test/`, `data/`, `scripts/`, `.config/`, plus `*.cabal` and `cabal.project` |

Edits under `openspec/`, top-level Markdown, and the `justfile` don't invalidate anything. Git-ignored files (`.tools/`, `dist/`, build outputs) are never inputs. When you add a top-level source directory, add it to `workspaceCacheInputs` in `.config/hk.pkl` too, or changes there can reuse a stale pass.

Nothing outside tracked files is keyed, including the GHC version and the `.tools/bin` binaries themselves. After a GHC or system library upgrade, or whenever you suspect a stale pass, force a full run:

```bash
hk cache clear && just check   # rerun every step and record the fresh passes
HK_CACHE=0 just check          # rerun every step without reading or recording results
```

`hk cache clear` deletes hk's whole cache directory, so other repositories using hk also lose their stored passes. An `HK_CACHE=0` run records nothing, so the next `just check` or commit runs the full gate again. Use `hk cache clear` when you plan to commit next.

#### Stan baseline

`.config/stan.toml` is the committed include/exclude baseline. Intent (see comments in that file for per-inspection notes):

| Class | Status |
|-------|--------|
| **Error** anti-patterns | Enforced |
| **Performance** | Enforced, with narrow justified excludes for `STAN-0206` (non-strict fields / package-wide StrictData deferred) and `STAN-0208` (`Text` length; domain stays on `Text`) |
| **Style** | Deferred |
| **Warning** | Deferred |
| **Infinite** category | Deferred |

Prefer fixing new findings over widening excludes. When you deliberately change the baseline, update `.config/stan.toml` comments and this table in the same change.

**Preferred single entrypoint:**

```bash
just check     # full gate (runs hk check; same steps as pre-commit, check-oriented)
just format    # preflight + ormolu inplace only (does not git add)
```

Do not run stan or weeder without a recent successful release build (`just build-release`, or step 2 of `just check`). They read `dist/release/hie/`. Coverage builds must not be treated as the HIE source for analyzers.

### Day-to-day commands

```bash
just check                 # full gate (release build + coverage-dev + analyzers)
just format                # preflight + ormolu inplace; does not stage files
just test                  # uninstrumented dev-flavor suite
just test Unit             # tasty pattern on the dev flavor
just coverage              # coverage-dev reports (the gate's coverage step)
just coverage Overlay      # one pattern on the coverage-dev binary
just coverage-release      # optimized coverage reports; not the gate
hk run pre-commit          # exercise the pre-commit hook without committing
hk cache clear && just check  # forced full run (see Reused results)

# After editing pin versions:
./scripts/install-dev-tools
```

### Tests

The test suite is a **tasty** harness under `test/` with domain modules (`test/Test/*.hs`) and a thin `test/Main.hs`. Fixtures live in `test/fixtures/`. Each test process sets `TMPDIR` to a short directory of its own before any test runs and removes it when the run ends, so a test run leaves no run roots in your real temp root; a run killed without cleanup can leave behind only that one directory.

Top-level tasty groups are **`Unit`** and **`Integration`** (isolation levels for coverage attribution):

| Level | Meaning |
|-------|---------|
| **Unit** | Single library concern; no multi-step apply/plan/commit spine; I/O limited to small committed fixtures or pure in-memory behavior. Property tests (QuickCheck) count as Unit technique. |
| **Integration** | Multi-module workflow; temporary overlay mutation; `ApplyEnv` / `PlanOps` / runners / multi-phase behavior. |
| **Overall** | Full suite (union used for the primary human markup and Overall summary row). |

```bash
just test                  # full suite (uninstrumented dev flavor)
just test Unit             # unit isolation group only
just test Integration      # integration isolation group only
just test Overlay          # tasty pattern filter (domain subset)
just coverage              # gate coverage: coverage-dev tests + Overall/Unit/Integration reports
just coverage-release      # optimized coverage reports; does not replace coverage-dev products
```

Smoke tests (`Test.SmokePlan`, `Test.SmokeImage`, `Test.SmokeContainer`, `Test.SmokeCheck`, and `Test.SmokeDefinitions` under **Unit**; `Test.SmokeRun` under **Integration**) drive the smoke planner, image ensure, tree snapshot, container adapter, check interpreter, and command pipeline through injected command fakes; they need no Docker daemon. `just test Smoke` runs them all.

Tasty’s `-p` / `--pattern` accepts a pattern over test names (see [tasty’s pattern syntax](https://github.com/UnkindPartition/tasty#patterns)). `just test <pattern>` passes that pattern through. Prefer `just coverage` or full `just check` before shipping; uninstrumented filters are for local iteration.

Every test has a **60 s timeout** by default (set once in `test/Main.hs`, so it holds for `just test`, `just coverage`, `just check`, and a direct `cabal test`). A test that exceeds it fails with `Timed out after 60s`, is named in the output, and makes the run exit non-zero; the other tests keep running. Override it for one run, for example when debugging under `+RTS -xc` or a debugger, with the environment variable or the tasty option; an explicit value wins over the default:

```bash
TASTY_TIMEOUT=5m just test Overlay                                   # longer, via environment
./scripts/with-flavor dev -- test all --test-options='--timeout=1s'  # shorter, via option
```

Rerun a timed-out test like any failing gate test: `just coverage <pattern>`.

### Coverage reports

| Artifact | Path |
|----------|------|
| Machine summary (Overall / Unit / Integration) | `coverage/summary.json` |
| Human HPC markup (Overall) | `coverage/html/` |
| Saved tix / XML | `coverage/tix/`, `coverage/xml/` |

Metrics are HPC-native: **expressions**, **alternatives**, and **booleans**. Scored modules are product library code under `src/` (and executable modules when present in the map). **`Update.Apply.TestSupport`** is excluded from the product denominator (scaffolding); the exclude list lives in `scripts/coverage` and should stay in sync with this note.

Generated coverage output is **gitignored** — do not commit HTML, `.tix`, or summary files. There is no committed floor/baseline file in phase 1.

### Edit → verify loop

1. Implement the change (prefer OpenSpec change tasks when one is active).
2. Format: `just format` or `.tools/bin/ormolu --mode inplace …` (`just format` does not `git add`; stage files yourself when you want them in a commit).
3. Tests: `just coverage` (or full `just check`). For a quick uninstrumented smoke: `just test`.
4. Fix hlint/stan/weeder findings; do not weaken configs without intent.
5. Re-run `just check` until green.
6. Mark OpenSpec tasks complete only when the relevant gate is green.

### If a hook or gate fails

| Symptom | What to do |
|---------|------------|
| `missing project tool: .tools/bin/...` | Run `./scripts/install-dev-tools` (or `just init` if hooks are also missing). `just check` does not install tools |
| ormolu wants a reformat | `just format` or `.tools/bin/ormolu --mode inplace path/to/File.hs` (`just format` does not stage) |
| pre-commit fails on ormolu | Pre-commit only checks. Run `just format`, `git add` the reformatted files, and commit again |
| a reused pass looks stale (`(passed before, unchanged)` after a toolchain change) | `hk cache clear && just check` reruns every step and records the result. See [Reused results](#reused-results) |
| build fails on a compiler warning (`-Werror`) | Fix the code; do not suppress the warning. `just build-release` reproduces it. See [Compiler warnings](#compiler-warnings) |
| tests / build fail | Fix compile/test errors; `just test` or `just coverage` locally |
| coverage gate fails | The binary is coverage-dev. Rerun `just coverage <pattern>`. For a stack dump, see the `+RTS -xc` example above. A `Timed out after 60s` failure names the hung test: rerun it with `just coverage <pattern>`, and use `TASTY_TIMEOUT=<value>` to change the 60 s default for that run |
| coverage report missing / script error | Ensure `hpc` is on PATH (ships with GHC); inspect `scripts/coverage` output; confirm `.tix` under `dist/coverage-dev/.../hpc/vanilla/tix/` |
| hlint hints | Apply suggestions or adjust code; default hlint must be clean. For `Avoid restricted flags`, delete the `OPTIONS_GHC` pragma and fix the warning |
| stan observations | Fix code; update `.config/stan.toml` only with intent (baseline excludes are deliberate) |
| weeder weeds (exit 228) | Remove dead code or adjust `.config/weeder.toml` `roots` / `root-modules` with justification |
| weeder GHC/HIE mismatch | Rebuild with project GHC: `just build-release`; reinstall weeder via `./scripts/install-dev-tools` if the tool was built with the wrong GHC |
| Stale HIE after deleting modules | `just clean release && just build-release` |

### OpenSpec

Product behavior is specified under OpenSpec:

- Main specs: `openspec/specs/`
- Active changes: `openspec/changes/<name>/`
- When implementing a change: follow that change’s `tasks.md`; keep artifacts updated if design shifts.
- **Documentation sync** (`project-docs`): when a change alters the operator CLI/config surface, quality pipeline/bootstrap, or agent process, update the relevant of `README.md` / `CONTRIBUTING.md` / `AGENTS.md` **in the same change**. Policy: `openspec/specs/project-docs/`.

### Bumping the prefix bootstrap pin

The [prefix smoke image](README.md#prefix-smoke-image) runs Gentoo's `bootstrap-prefix.sh` from a pinned upstream commit with local patches. Everything that defines the bootstrap lives under `data/prefix/` and is embedded at compile time:

- `bootstrap.pin`: the upstream commit, the script's sha256, and the raw URL template;
- `patches/NNNN-*.patch`: the local patch series, applied in order; each patch starts with a header naming the fix and its **root cause**;
- `ccache.pin`: the static ccache tarball used only while bootstrapping;
- `centos7.digests`, `mirrors`, `RPM-GPG-KEY-EPEL-7`: the pinned `centos:7` digests and the archive mirrors.

Changing any of them changes the bootstrap identity, so every operator's next prefix ensure re-runs the multi-hour bootstrap. A bump is therefore deliberate, and **each bump is its own OpenSpec change**:

1. Run the patch check (dry mode, no pin rewrite, no Docker) against the target commit, the newest upstream commit by default:

   ```bash
   scripts/bump-prefix-bootstrap --check-patches            # newest upstream commit
   scripts/bump-prefix-bootstrap --check-patches f27d934    # a given commit
   ```

   It reports each patch as `applies`, `already merged` (it reverse-applies: delete the patch in the same change), or `conflicts` (refresh the patch against the new script; a conflict stops the bump).
2. Review upstream's diff (`git log -p <pinned>..<target> -- scripts/bootstrap-prefix.sh` in a gentoo/prefix clone) against each patch's stated root cause: whether upstream fixed the cause, moved it, or made a patch wrong while it still applies. Record the outcome per patch in the change's design.
3. Run the harness without `--check-patches`. It rewrites `bootstrap.pin`, runs one validation bootstrap in a throwaway `centos:7` container with the static ccache and a persistent compile cache volume (`mndz-prefix-bump-ccache`; `--drop-cache` removes it afterwards), then verifies the prefix (C++ hello world, program interpreter under `EPREFIX`, glibc version, package count), prints the stage timings, and removes the container. The validation run and its verification must pass; record the timings in the change.
4. Update the test fixtures (`test/fixtures/prefix/bootstrap-prefix-<commit>.sh`) and the pinned hashes the tests assert, then pass `just check`.

The stale-pin warning operators see (see the README) only reports that upstream moved on; it never bumps anything.

### Project layout (short)

```
app/                 executable
src/                 library
test/                tasty suite: Main.hs (Unit/Integration groups), Test/* modules, fixtures/
justfile             contributor recipes (just 1.55+)
scripts/with-flavor  Cabal flavor flags and build directories
scripts/install-dev-tools
scripts/coverage     HPC coverage entrypoint (coverage-dev by default)
scripts/bump-prefix-bootstrap  prefix bootstrap pin bump harness
data/prefix/         prefix bootstrap pin, patches, mirrors (embedded at compile time)
coverage/            generated reports (gitignored)
.config/hk.pkl       hook configuration
.config/weeder.toml  weeder roots
.config/stan.toml    Stan baseline checks
.config/hlint.yaml   hlint additions to the default hints
cabal.project        package + tool pins
openspec/            product specs and change proposals
README.md            build, run, configuration
AGENTS.md            guidance for AI coding agents
```

### Generated / local-only paths (gitignored)

| Path | Purpose |
|------|---------|
| `.tools/` | Installed tool binaries + install temp dir |
| `dist/` | Flavor build trees (`dist/dev`, `dist/release`, `dist/coverage-dev`, `dist/coverage-release`) |
| `dist/release/hie/` | HIE collected from the release build for stan/weeder |
| `.hie/` | Legacy HIE tree; still ignored. Analysis reads `dist/release/hie/` |
| `dist-newstyle/` | Previous Cabal build tree; still ignored. Flavor builds do not use it |

### Checking progress in a terminal

After `just build-release`, run `scripts/test-progress-terminal` with Python 3,
tmux (tested on 3.8) and the project's GHC and Cabal on PATH. It compiles
`scripts/ProgressProbe.hs` in a temporary directory, stops there if the
compiler reports a warning, runs with 120 ms draws
and uses a private tmux socket. It checks physical and joined captures
including history across a split, zoom, layout changes, pause and teardown.
It needs no overlay or Docker. To reproduce manually, run
`cabal exec --builddir=dist/release -- runghc -package=mndz-overlay-manager scripts/ProgressProbe.hs`
in a terminal with echo disabled. Resize between presses of Enter to pause,
resume, clear and exit. Restore echo afterwards. A resize can leave even a
complete old header above the live rows. xterm clipped the same lines that
tmux reflowed, so erasing predicted continuations can lose preceding output.
