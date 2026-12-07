# Spec Delta

## MODIFIED Requirements

### Requirement: Blocking quality pipeline

The configured git pre-commit hook and the project quality check entrypoint SHALL run the following steps in order, and SHALL fail the overall run if any step fails:

1. ormolu (format verification)
2. non-coverage release-flavor build that emits HIE for static analysis
3. coverage-enabled tests and coverage report generation on the debug coverage flavor (Cabal `--enable-coverage` via the documented coverage entrypoint), which is the blocking test gate
4. hlint
5. stan
6. weeder

All six steps are blocking. The pipeline SHALL NOT rely on a separate uninstrumented `cabal test all` as the sole test gate when the coverage entrypoint is configured. Stan and weeder SHALL use HIE from the non-coverage release-flavor build, not HIE emitted by a coverage build. The optimized coverage flavor SHALL NOT be a step of this pipeline.

#### Scenario: Successful clean tree

- **WHEN** `.tools/bin` contains all required tools, the tree is ormolu-clean, the non-coverage release build succeeds, debug-coverage tests pass, required coverage reports are produced, and hlint, stan, and weeder report no failures
- **THEN** the quality check entrypoint exits successfully

#### Scenario: Test failure blocks the pipeline

- **WHEN** debug-coverage tests fail
- **THEN** the overall hook or check fails and subsequent analyzer steps are not required to report success

#### Scenario: Coverage report failure blocks the pipeline

- **WHEN** debug-coverage tests pass but the coverage entrypoint fails to produce required reports
- **THEN** the overall hook or check fails

#### Scenario: Formatter issues are enforced

- **WHEN** staged or selected Haskell sources are not formatted according to ormolu
- **THEN** the overall hook or check fails

#### Scenario: Analyzer failure blocks the pipeline

- **WHEN** hlint, stan, or weeder exits with a failure status
- **THEN** the overall hook or check fails

#### Scenario: HIE build remains non-coverage

- **WHEN** the quality pipeline runs stan or weeder after a successful pipeline build step
- **THEN** analysis uses HIE produced by the non-coverage release-flavor build, not HIE from the debug coverage build or the optimized coverage flavor

## REMOVED Requirements

### Requirement: hk fix does not stage formatted files

**Reason**: Pre-commit no longer formats or restages files, so the allowance for restaging already-staged formatted files is gone. The rest of the requirement is restated in "Formatting entrypoints do not stage files" and "Pre-commit is check-oriented".
**Migration**: Run `just format` (or `hk fix`) before committing and stage the formatted files yourself. A commit with unformatted staged Haskell fails instead of being reformatted.

## ADDED Requirements

### Requirement: Formatting entrypoints do not stage files

The project’s `hk fix` entrypoint SHALL format selected Haskell sources in place and SHALL NOT add them to the git index. `hk check` SHALL NOT format in place and SHALL NOT stage files as part of the format step.

#### Scenario: hk fix leaves the index unchanged

- **WHEN** a contributor or agent runs `hk fix` and ormolu rewrites one or more tracked Haskell files
- **THEN** those files are updated on disk
- **AND** they are not staged solely because `hk fix` ran

#### Scenario: hk check does not stage

- **WHEN** a contributor runs `hk check` and sources are already ormolu-clean
- **THEN** the format step does not modify files
- **AND** the git index is not changed by that step

### Requirement: Pre-commit is check-oriented

The pre-commit hook SHALL only check. It SHALL NOT format, rewrite, or restage files. It SHALL stash unstaged hunks before its checks run, so it checks exactly the content being committed, and SHALL restore them afterwards without staging them.

#### Scenario: Pre-commit does not format staged sources

- **WHEN** a contributor stages a Haskell file that is not ormolu-clean and creates a commit
- **THEN** the pre-commit hook fails without rewriting that file
- **AND** the commit is not created

#### Scenario: Pre-commit checks only staged content

- **WHEN** a contributor has staged Haskell files, has unstaged hunks in the worktree, and creates a commit
- **THEN** pre-commit checks the staged content without the unstaged hunks
- **AND** after the hook finishes, the unstaged hunks are still in the worktree and not staged

### Requirement: Quality steps reuse passing results

Each quality pipeline step except the tool preflight SHALL be reported as passed, without rerunning, when it already passed in a cache-enabled `hk check` or pre-commit on byte-identical content of every input it depends on. A reused pass counts as the step running and passing. A step that failed, or whose inputs changed since it last passed, SHALL run. The tool preflight SHALL run on every hook and check.

#### Scenario: Commit after a green check reuses results

- **WHEN** `hk check` passes and the contributor then commits exactly the changes that check saw, with no further edits to step inputs
- **THEN** pre-commit reports each step except the preflight as previously passed and does not rerun it
- **AND** the commit is created

#### Scenario: Changed source reruns affected steps

- **WHEN** a Haskell source under `src/` changes after a passing `hk check`
- **THEN** the next hook or check reruns every step whose inputs include that file

#### Scenario: Failed step is not reused

- **WHEN** a step failed on its previous run and its inputs are unchanged
- **THEN** the next hook or check runs that step again

#### Scenario: Preflight always runs

- **WHEN** every other step's inputs are unchanged since they passed
- **THEN** the tool preflight still runs and still fails if a required tool is missing

### Requirement: Reused results are keyed on source and pin files

The format and lint steps SHALL treat every tracked Haskell source and the tool pin files as inputs. The build, coverage, stan, and weeder steps SHALL treat as inputs every tracked file under `app/`, `src/`, `test/`, `cbits/`, `data/`, `scripts/`, and `.config/`, plus the package `.cabal` file and `cabal.project`. Files outside those paths SHALL NOT invalidate a reused result.

#### Scenario: Tool pin bump reruns format and lint

- **WHEN** a tool version pin in `scripts/install-dev-tools` or `cabal.project` changes after a passing `hk check`
- **THEN** the next hook or check reruns ormolu and hlint

#### Scenario: Test fixture change reruns the test gate

- **WHEN** a file under `test/fixtures/` or `data/` changes after a passing `hk check`
- **THEN** the next hook or check reruns the build and coverage steps

#### Scenario: Planning and documentation edits do not invalidate results

- **WHEN** only files under `openspec/` or top-level Markdown files change after a passing `hk check`
- **THEN** the next hook or check reuses the build, coverage, stan, and weeder results

### Requirement: Uncached quality run on demand

Contributors SHALL be able to force every quality step to run regardless of earlier passes: `hk cache clear` before a check forces a run that records its passes, and `HK_CACHE=0` forces a run that records none. `CONTRIBUTING.md` SHALL document both and SHALL name a compiler upgrade as a case that needs a forced run.

#### Scenario: Clearing the cache forces a full run that is then reused

- **WHEN** a contributor runs `hk cache clear && just check` after a passing `just check` with no input changes
- **THEN** every step runs again
- **AND** a following commit with no further input changes reports each step except the preflight as previously passed

#### Scenario: HK_CACHE=0 runs everything and records nothing

- **WHEN** a contributor runs `HK_CACHE=0 just check` after a passing `just check` with no input changes
- **THEN** every step runs again
- **AND** that run records no passes for later reuse

#### Scenario: Forced runs are documented

- **WHEN** a reader looks up the quality pipeline in `CONTRIBUTING.md`
- **THEN** it describes `hk cache clear && just check` as the way to force a full run, notes that `HK_CACHE=0` records no passes, and names a GHC upgrade as a reason to force a run
