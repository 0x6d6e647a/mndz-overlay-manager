# Spec Delta

## ADDED Requirements

### Requirement: Smoke help documents smoke types

`smoke --help` SHALL document `--type` with its values `native`, `prefix`, and `all` and its default `all`. It SHALL describe the native type as a current Gentoo stage3 container and the prefix type as a Gentoo Prefix on CentOS 7. It SHALL state that the first prefix image build can take several hours, and document `--reset-prefix-image` as forcing a fresh prefix bootstrap.

#### Scenario: Type help

- **WHEN** the user runs `smoke --help`
- **THEN** the usage text documents `--type native|prefix|all` with default `all` and documents `--reset-prefix-image`
- **AND** the program exits with status `0` without loading configuration

## MODIFIED Requirements

### Requirement: Update help describes gated publishing

`update --help` SHALL state that every update is smoke-tested in both smoke types, native and prefix, before anything is published or committed. It SHALL state that successful updates are committed and the overlay is pushed. It SHALL document `--no-compile-cache` as running the gate's smoke runs without the per-package compile cache.

#### Scenario: Gate and push in help

- **WHEN** the user runs `update --help`
- **THEN** the usage text mentions the smoke test before publishing and the overlay push
- **AND** it documents `--no-compile-cache`

#### Scenario: Both types named

- **WHEN** the user runs `update --help`
- **THEN** the usage text states that updates are smoke-tested in both the native and prefix types
