# Proposal

## Why

The manager builds with 8 compiler warnings, and the test suite's `-Wno-unused-imports` hides 862 more. Nothing fails on them, so new ones land unnoticed. The compiler prints a warning only when it compiles a module, so an incremental build looks clean even when it is not.

## What Changes

- **Gate.** Every release-flavor build fails on any compiler warning in the library, the executable or the tests, and in the C code generated for their bindings to C. That build is the first compile step of `just check` and pre-commit. Dev and coverage builds still only print warnings.
- **Warning set.** Every component adds `-Wcompat`, `-Wredundant-constraints`, `-Wunused-packages` and `-Wincomplete-record-selectors` to `-Wall`. The C generated for `.hsc` modules gets `-Wall -Wextra`. Deprecations count like any other warning.
- **Cleanup.** All existing warnings are fixed and the test suite's `-Wno-unused-imports` is removed. Three dependencies that nothing needs are dropped: `optparse-applicative` and `toml-parser` from the executable, and `QuickCheck` from the tests.
- **No silencing.** hlint rejects `OPTIONS_GHC` pragmas. `CONTRIBUTING.md` and `AGENTS.md` say to fix a warning, not suppress it.
- **Progress probe.** `scripts/test-progress-terminal` compiles its probe with `-Wall -Werror`.
- **Safer types.** `PlannedWork` and `GitOps` are reshaped so that reading a field from the wrong constructor does not compile. The dependency work of an update travels as one named value, so its three version lists cannot be swapped at that call. Behavior does not change.

## Non-goals

- Banning partial record fields (`-Wpartial-fields`). Ten other types keep theirs, and the gate rejects unsafe reads of them.
- Removing record field names that no code uses. They document the values.
- Removing the optional lock subdirectory of `Uv` and `Pdm`, which no package sets.
- Failing dev or coverage builds on warnings.
- Changing the Stan or weeder baselines.
- Any change to the CLI, the configuration, or what `update` does.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `git-hooks-quality-gates`: release builds fail on compiler warnings, one warning set applies to every component, lint rejects per-file compiler options, and the lint step's reused results depend on its configuration file.
- `project-docs`: `CONTRIBUTING.md` documents the warning policy, and `AGENTS.md` tells agents to fix warnings.

## Impact

- **Build**: `mndz-overlay-manager.cabal`, `scripts/with-flavor`, `.config/hk.pkl`, a new `.config/hlint.yaml`, and `scripts/test-progress-terminal`. `just build-release`, `just run-release` and `just test-release` also fail on warnings.
- **Product code**: `src/Update/Git.hs`, `src/Update/Apply.hs`, modules under `src/Update/Apply/`, `src/Update/Spine.hs`, `src/Update/Materialize/Floors.hs`, `src/Smoke/Definitions.hs` and `app/Main.hs`.
- **Tests**: import cleanup in 27 files, 41 git stand-ins in 12 files, and 21 unsafe field reads in 3 files.
- **Docs**: `CONTRIBUTING.md` and `AGENTS.md`.
- **Order**: implementation starts after `replace-c-shims-with-haskell` is committed, so that no C sources remain, and before `fix-autolith-lode-packaging`, which then lands under the new gate.
