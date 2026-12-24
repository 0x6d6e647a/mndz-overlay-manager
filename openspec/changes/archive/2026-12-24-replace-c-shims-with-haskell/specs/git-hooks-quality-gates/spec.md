# Spec Delta

## MODIFIED Requirements

### Requirement: Reused results are keyed on source and pin files

The format and lint steps SHALL treat every tracked Haskell source and the tool pin files as inputs. The build, coverage, stan, and weeder steps SHALL treat as inputs every tracked file under `app/`, `src/`, `test/`, `data/`, `scripts/`, and `.config/`, plus the package `.cabal` file and `cabal.project`. Files outside those paths SHALL NOT invalidate a reused result.

#### Scenario: Tool pin bump reruns format and lint

- **WHEN** a tool version pin in `scripts/install-dev-tools` or `cabal.project` changes after a passing `hk check`
- **THEN** the next hook or check reruns ormolu and hlint

#### Scenario: Test fixture change reruns the test gate

- **WHEN** a file under `test/fixtures/` or `data/` changes after a passing `hk check`
- **THEN** the next hook or check reruns the build and coverage steps

#### Scenario: Planning and documentation edits do not invalidate results

- **WHEN** only files under `openspec/` or top-level Markdown files change after a passing `hk check`
- **THEN** the next hook or check reuses the build, coverage, stan, and weeder results
