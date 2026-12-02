# Spec Delta

## MODIFIED Requirements

### Requirement: Definitions carry the smoke their package's spec describes

When a package's capability spec states smoke commands and their expected results, the package's definition SHALL include checks that run those commands and assert those results, using the installed version where the spec names a seed version.

#### Scenario: Accepted non-zero exit

- **WHEN** `qlot --version` prints a line containing the installed version and exits with status `255`
- **THEN** the qlot version check passes

#### Scenario: Functional check

- **WHEN** `dev-util/cargo-outdated` is tested
- **THEN** a check runs `cargo outdated` in a throwaway crate that depends on `libc = "0.1"` and passes only when the report lists `libc`

#### Scenario: Start without arguments

- **WHEN** `dev-util/autolith` is tested after installation
- **THEN** checks assert the candidate version, healthy active and recovery cores, required runtime data and manifest inputs, and a clean packaged Git tree
- **AND** a non-root trailing-slash clone obtains the packaged commit
- **AND** from 0.72.0, forcing active execution to fail with fresh user state exits with the injected status, prints the pristine-session advice, and does not start recovery
- **AND** explicitly requesting recovery with fresh user state reaches pristine committed source and returns the candidate version
- **AND** positive offline checks exercise the relocated helper and verify Gentoo bootstrap guidance

#### Scenario: Earlier version keeps automatic recovery

- **WHEN** `dev-util/autolith` below 0.72.0 is tested and forcing active execution to fail with fresh user state exits successfully after recovery reaches pristine committed source and returns the candidate version
- **THEN** the forced-failure check passes
- **AND** the same outcome from 0.72.0 fails that check

#### Scenario: Failure and recovery are reported independently

- **WHEN** `dev-util/autolith` is tested and the forced active failure unexpectedly starts recovery, while explicit recovery still reaches pristine committed source
- **THEN** only the forced-failure check fails and the explicit-recovery check passes
