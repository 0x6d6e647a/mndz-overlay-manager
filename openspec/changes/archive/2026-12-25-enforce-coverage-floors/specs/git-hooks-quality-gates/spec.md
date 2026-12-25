# Spec Delta

## MODIFIED Requirements

### Requirement: Blocking quality pipeline

The configured git pre-commit hook and the project quality check entrypoint SHALL run the following steps in order, and SHALL fail the overall run if any step fails:

1. ormolu (format verification)
2. non-coverage release-flavor build that emits HIE for static analysis
3. coverage-enabled tests, coverage reports, and coverage checks on the debug coverage flavor (via the documented coverage entrypoint), which is the blocking test gate
4. hlint
5. stan
6. weeder

All six steps are blocking. The pipeline SHALL NOT rely on a separate uninstrumented `cabal test all` as the sole test gate when the coverage entrypoint is configured. Stan and weeder SHALL use HIE from the non-coverage release-flavor build, not HIE emitted by a coverage build. The optimized coverage flavor SHALL NOT be a step of this pipeline.

#### Scenario: Successful clean tree

- **WHEN** `.tools/bin` contains all required tools, the tree is ormolu-clean, the non-coverage release build succeeds, debug-coverage tests pass, required coverage reports are produced, every coverage check passes, and hlint, stan, and weeder report no failures
- **THEN** the quality check entrypoint exits successfully

#### Scenario: Test failure blocks the pipeline

- **WHEN** debug-coverage tests fail
- **THEN** the overall hook or check fails and subsequent analyzer steps are not required to report success

#### Scenario: Coverage report failure blocks the pipeline

- **WHEN** debug-coverage tests pass but the coverage entrypoint fails to produce required reports
- **THEN** the overall hook or check fails

#### Scenario: Failed coverage check blocks the pipeline

- **WHEN** debug-coverage tests pass and reports are produced, but coverage is below a committed floor or another coverage check fails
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
