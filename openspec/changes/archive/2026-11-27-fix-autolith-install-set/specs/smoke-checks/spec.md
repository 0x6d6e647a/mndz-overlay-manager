# Smoke checks spec delta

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
- **AND** forcing active execution to fail with fresh user state reaches pristine committed source and returns the candidate version
- **AND** positive offline checks exercise the relocated helper and verify Gentoo bootstrap guidance
