# Proposal

## Why

The example tests only cover inputs that someone thought of. Comparing the parsers, the version order and the ebuild rewrites with their references (Python `packaging` and `tomllib`, Portage, bash, rustc, npm) on generated inputs turned up faults that no example test had found, and several of them give a wrong result without any message.

One of them is visible in the overlay: since 0.21.4, every published `dev-util/autolith` ebuild has a garbled error message, because the SBCL atom rewrite also changed text outside the dependencies. No current package triggers the others.

## What Changes

**Ebuild text**

- One shared reader for variable assignments understands every quoting form that the shell does. It refuses an assignment that it cannot read, where rewrites today delete or damage the lines below it.
- Rewrites of runtime dependencies change only atoms of exactly that package, and only in dependency variables. Comments, messages and packages such as `dev-lang/go-bootstrap` stay as they are, and USE flags on the atom are kept.
- A missing dependency is added so that it takes effect. Today a new `BDEPEND` can be placed above an existing one that overwrites it.
- New lines are never inserted into a wrapped `inherit` command or an `if` block.

**Python slots**

- `requires-python` is compared with the real Python version of a slot, not with `major.minor`: the stable version for plain lanes, and the newest keyworded one for tilde lanes.
- Alpha and beta versions of Python are not slots. Release candidates already are not.
- A Gentoo runtime ebuild that cannot be read is skipped with a warning. An overlay ebuild that cannot be read fails its package.

**Other readers**

- `[build-system]` is read as TOML, so forms that the hand-written scanner misses no longer fall back to setuptools.
- Overlay dependencies that an ebuild names through its own variable, such as `${COMMON}`, are seen by the dependency check.
- Cargo conditions with a trailing comma, `cfg(true)` and `cfg(false)` can be evaluated.
- A version number too large to store stays text instead of turning into a small number. The rules for trailing and leading zeros are written down, and do not change.
- Smaller faults: terminal colours in pdm output, trailing text in uv freeze output, and slow reading of very long dependency values.

**Tests**

- Property tests beside the example tests of each module, with 1,000 cases and a fixed seed in the gate, and a `just properties` recipe for long random runs.
- Stored tables of reference answers, with the tool versions, so that the suite needs no Python, Portage or network.
- An example test for every fault found.

## Non-goals

- Hedgehog, state machines and LiquidHaskell.
- General tests for `Update.Apply.Materialize`. That is the next change.
- A complete PEP 440, shell or ebuild parser. Array assignments such as `GIT_CRATES=( … )` keep their own code.
- Portage's order for `1.0` and `1.0.0`, and keeping leading zeros in versions.
- Globs such as `=cat/pkg-1*` in overlay dependencies. They stay refused.
- What `just check` does on a clean tree.
- Editing published ebuilds. The garbled autolith message is a follow-up in the overlay.

## Capabilities

### New Capabilities

- `ebuild-assignments`: how the program reads variable assignments in ebuilds, what it refuses, and what a rewrite may change.

### Modified Capabilities

- `runtime-lanes`: which Python version stands for a slot, pre-releases, and unreadable runtime ebuilds.
- `ebuild-version`: trailing zeros, leading zeros and very large numbers.
- `overlay-atom-closure`: dependencies named through a variable of the same ebuild.
- `cargo-crates-assets`: more forms of Cargo conditions.
- `uv-deps-assets`: build requirements are read as TOML, and freeze lines are read whole.
- `pdm-deps-assets`: the same for build requirements, plus styled output and the Python version that a build backend must support.
- `test-coverage`: seed, number of cases, stored reference answers, and property tests that cannot pass without testing anything.
- `dev-task-runner`: the recipe for long random runs.

## Impact

- **Product code**: two new modules, `Update.EbuildText` for ebuild assignments and `Update.DependText` for dependency atoms. The readers and rewrites that now use them: `Update.EbuildEdit`, `Update.AtomClosure`, `Update.Runtime.Ceilings`, `Update.Adequacy`, `Update.Apply.*`, `Update.Materialize.Ensure`, `Update.Cargo.Crates` and the smoke planner. The parsers with faults of their own: `Update.Uv.Python`, `Update.Uv.Pack`, `Update.Pdm.Pack`, `Update.Pdm.Deps`, `Update.Cargo.Msrv`, `Update.Engines` and `Overlay.Version`. The planning modules (`Update.Check`, `Update.Deps.Plan`, `Update.Go.Plan`, `Update.PlanReport`) pass on the warning, and `Update.CheckCache` has a new version number.
- **Operators**: `update` can now refuse an ebuild that it used to damage, and `outdated` and `update` can warn about a Gentoo ebuild. There is no change to the CLI or the configuration. Stored check results from before the change are ignored once, because their ceilings can be wrong. Rewriting the current overlay ebuilds with unchanged values gives the same bytes as before.
- **Tests**: `test/Main.hs`, properties in the affected test modules, and `test/fixtures/references/`.
- **Gate**: the suite takes about 3 s more (14.0 s before, 16.7 s after), and `.config/coverage.floors` has higher values: 86.5 for expressions and 77.0 for alternatives.
- **Docs**: `CONTRIBUTING.md`, and `README.md` for the refusals and the warning.
- **Dependencies**: none. `toml-parser` and `tasty-quickcheck` are already used.
