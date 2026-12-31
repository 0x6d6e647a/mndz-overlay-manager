# dev-task-runner Specification

## Purpose

Just recipes are the contributor and agent entry point for building, testing, running the manager, coverage, and the quality gate, with separate build flavors so those activities do not recompile each other.

## Requirements

### Requirement: Just is the documented task entry

The repository SHALL provide a justfile at the repository root as the documented entry point for building, testing, running the manager, coverage, and the quality-gate shortcuts. `just` SHALL be a system tool, not a binary installed by the install-dev-tools script. Running `just` with no recipe SHALL list the recipes and SHALL NOT launch the manager.

#### Scenario: Bare just lists recipes

- **WHEN** a contributor runs `just` in the repository root with no recipe name
- **THEN** just lists the documented recipes and does not start the manager

#### Scenario: Just is not a project-local quality tool

- **WHEN** a contributor runs the install-dev-tools script
- **THEN** that script does not install `just` into `.tools/bin`

### Requirement: Run recipe forwards manager arguments

The `run` recipe SHALL invoke the manager and forward every argument after the recipe name, in order, as the manager's own arguments. Global options remain before the work command, matching the manager's parser. A leading `--` that the task runner uses only to separate its own flags SHALL NOT be passed to the manager. The recipe's exit status SHALL be the manager's exit status. The recipe SHALL leave the manager's standard input, output, and error attached to the contributor's terminal.

#### Scenario: Globals stay before the work command

- **WHEN** a contributor runs `just run --jobs 4 outdated --refresh crush`
- **THEN** the manager receives `--jobs`, `4`, `outdated`, `--refresh`, and `crush` in that order

#### Scenario: A separator is not a manager argument

- **WHEN** a contributor runs `just run -- --jobs 4 outdated crush`
- **THEN** the manager receives `--jobs`, `4`, `outdated`, and `crush`, and does not receive a leading `--`

#### Scenario: Interactive token prompt still reaches the terminal

- **WHEN** a contributor runs `just run github-token` on a controlling terminal
- **THEN** the manager's prompts are read from that terminal

### Requirement: Short build recipes are the dev flavor

`build`, `test`, and `run` SHALL use the dev flavor: unoptimized compilation, debug info, and runtime stack provenance. `test` SHALL run the uninstrumented suite. When `test` is given a pattern, it SHALL restrict the suite to that pattern. `build`, `test`, and `run` SHALL NOT accept extra Cabal flags.

`build-release`, `test-release`, and `run-release` SHALL use the release flavor: Cabal's default optimization (level 1), without the dev flavor's debug info or stack-provenance flags. `test-release` SHALL run the uninstrumented suite.

The task runner SHALL NOT define a separate recipe for each manager work command. Work commands are arguments to `run` or `run-release`.

#### Scenario: Short test recipe is unoptimized and uninstrumented

- **WHEN** a contributor runs `just test`
- **THEN** the suite runs from the dev flavor, without coverage instrumentation

#### Scenario: Test pattern filters the suite

- **WHEN** a contributor runs `just test Unit`
- **THEN** only tests matching that pattern run, still on the dev flavor

#### Scenario: Release run is optimized

- **WHEN** a contributor runs `just run-release list`
- **THEN** the manager binary that runs was built with the release flavor, not the dev flavor

#### Scenario: No per-command work recipes

- **WHEN** a contributor lists just recipes
- **THEN** `outdated`, `update`, `gencache`, `eclean`, `list`, and `github-token` are not recipes

### Requirement: Coverage recipes use separate flavors

`coverage` SHALL run the debug coverage flavor: the dev flavor's compile flags plus coverage instrumentation. With no pattern, `coverage` SHALL produce the gate's Overall, Unit, and Integration reports. With a pattern, `coverage` SHALL rerun that pattern on the same debug coverage flavor.

`coverage-release` SHALL run coverage instrumentation on the release flavor and SHALL NOT be part of the quality gate. Neither coverage recipe SHALL replace the other flavor's build products.

#### Scenario: Coverage with no pattern is the gate report

- **WHEN** a contributor runs `just coverage` with no pattern
- **THEN** the debug coverage flavor runs and the Overall, Unit, and Integration reports are produced

#### Scenario: Coverage pattern reruns one test on the debug flavor

- **WHEN** a contributor runs `just coverage Overlay`
- **THEN** only tests matching that pattern run, on the debug coverage flavor

#### Scenario: Optimized coverage is not the gate

- **WHEN** a contributor runs `just coverage-release`
- **THEN** the release coverage flavor runs, and a failure of that recipe is not by itself a quality-gate failure

### Requirement: Flavors do not recompile each other

Dev, release, coverage-dev, and coverage-release SHALL use separate build directories. Building one flavor SHALL NOT discard or invalidate object files of another flavor whose sources and flags are unchanged.

#### Scenario: Dev then release then dev

- **WHEN** a contributor runs a successful `just build`, then `just build-release`, then `just build` again, and no sources changed
- **THEN** the second `just build` does not recompile the dev flavor's unchanged modules

#### Scenario: Gate coverage does not wipe the dev build

- **WHEN** a contributor runs a successful `just build` and then `just coverage`, and no sources changed
- **THEN** the dev flavor's object files are still present and a later `just build` does not recompile unchanged modules

### Requirement: Quality shortcuts

`check` SHALL run the full quality gate and SHALL NOT install missing tools. `format` SHALL run ormolu in place on Haskell sources and SHALL NOT stage files and SHALL NOT run other fixers. `hlint` SHALL run only the hlint step. `stan` and `weeder` SHALL analyze HIE from the non-coverage release build, and SHALL build that release flavor first when its HIE is missing or stale.

`init` SHALL install project-local quality tools and then install the repository git hooks. `init` SHALL NOT build the manager. `check` SHALL NOT depend on `init`.

#### Scenario: Check does not install tools

- **WHEN** a required tool binary is missing from `.tools/bin` and a contributor runs `just check`
- **THEN** the check fails and does not install the tool

#### Scenario: Format is ormolu only and does not stage

- **WHEN** a contributor runs `just format` and ormolu rewrites a tracked Haskell file
- **THEN** that file is formatted in place, the file is not staged by the recipe, and no other fixer runs

#### Scenario: Init installs tools and hooks only

- **WHEN** a contributor runs `just init` from a checkout whose tools and hooks are not yet installed
- **THEN** `.tools/bin` gains the quality-tool binaries and the git hooks are installed, and the manager is not built

### Requirement: Clean Just build outputs

The task runner SHALL provide `just clean [flavor]`. It SHALL accept `dev`, `release`, `coverage-dev`, `coverage-release`, or `all`, and SHALL default to `dev`. A named flavor SHALL remove only its corresponding `dist/<flavor>/` tree, and the parent `dist/` directory can remain empty. The `all` selection SHALL recursively remove `dist/` and `coverage/`. Every selection SHALL preserve `dist-newstyle/`.

#### Scenario: Default cleanup targets dev

- **WHEN** a contributor runs `just clean` or `just clean dev`
- **THEN** the dev build tree is removed and the other flavor trees and coverage reports are preserved

#### Scenario: Release cleanup removes collected HIE

- **WHEN** a contributor runs `just clean release`
- **THEN** the release build tree and its collected HIE are removed and the other flavor trees and coverage reports are preserved

#### Scenario: Each coverage flavor can be cleaned independently

- **WHEN** a contributor runs `just clean coverage-dev` or `just clean coverage-release`
- **THEN** only the selected flavor tree is removed and shared coverage reports are preserved

#### Scenario: All cleans Just workflow outputs

- **WHEN** a contributor runs `just clean all` with an extra entry under `dist/`
- **THEN** the entire `dist/` tree, including the extra entry, and the entire `coverage/` tree are removed and `dist-newstyle/` and other repository outputs are preserved

### Requirement: Cleanup validates selection and tolerates absent outputs

The cleanup recipe SHALL fail before deleting any files if the selection is unsupported. It SHALL succeed when the selected output paths are already absent.

#### Scenario: Invalid selection leaves outputs intact

- **WHEN** a contributor passes an unsupported flavor or path-like argument
- **THEN** cleanup exits unsuccessfully and removes nothing

#### Scenario: Repeated cleanup succeeds

- **WHEN** a contributor repeats a successful cleanup before rebuilding
- **THEN** cleanup succeeds with the selected paths still absent

### Requirement: Only the full coverage recipe checks the floors

`coverage` with no pattern SHALL run the same coverage checks as the quality gate and SHALL fail when one of them fails. `coverage` with a pattern and `coverage-release` SHALL NOT fail because of a coverage percentage.

#### Scenario: Full coverage run below a floor

- **WHEN** a contributor runs `just coverage` with no pattern and coverage is below a committed floor
- **THEN** the recipe exits with a non-zero status and prints the same failure as the quality gate

#### Scenario: Pattern run reaches little code

- **WHEN** a contributor runs `just coverage Overlay` and the matching tests pass
- **THEN** the recipe exits successfully, although those tests alone cover far less than the floors

### Requirement: Long random property runs

`just properties` SHALL run only the property tests, on the dev flavor, with a new random seed for each run and many more cases than the gate. It SHALL accept the number of cases as an argument and SHALL print the seed before the tests start. The recipe SHALL NOT be part of the quality gate.

#### Scenario: Default run

- **WHEN** a contributor runs `just properties` twice
- **THEN** the two runs print different seeds and test different inputs

#### Scenario: Chosen number of cases

- **WHEN** a contributor runs `just properties 5000`
- **THEN** each property runs 5,000 cases

#### Scenario: Repeating a failure

- **WHEN** a long run fails
- **THEN** its output has the values needed to run the same failing case again with `just test`

### Requirement: The weeder recipe also checks test-only code

`just weeder` SHALL run the weeder step and then the test-only code step, both on the release flavor's collected files. It SHALL fail when either step fails.

#### Scenario: Test-only code fails the recipe

- **WHEN** the library holds a group of definitions over the test-only code limit, weeder itself finds nothing, and a contributor runs `just weeder`
- **THEN** the recipe fails with the message of the test-only code step

#### Scenario: Release build comes first

- **WHEN** a contributor edits a library module and runs `just weeder`
- **THEN** the release flavor is built before either step runs
