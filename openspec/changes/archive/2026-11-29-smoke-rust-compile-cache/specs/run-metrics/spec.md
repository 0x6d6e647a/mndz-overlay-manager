# Spec Delta

## MODIFIED Requirements

### Requirement: Smoke compile cache statistics are recorded

When recording, each smoke run that used the compile cache SHALL record its ccache hits and misses, its Rust cache hits and misses, the number of Rust compiles that could not be cached grouped by reason, the number of Go cache entries it added, and the result of a Go trim check when one ran. Each smoke command SHALL record the compile cache size before and after cleanup and the number of package caches removed.

#### Scenario: Run statistics

- **WHEN** the run of `dev-util/crush-0.101.0` finishes with the compile cache on while recording
- **THEN** the run metrics for that run contain its ccache hit and miss counts and its Go cache entries added

#### Scenario: Failed trim check is recorded

- **WHEN** the Go trim check fails during a recorded smoke command
- **THEN** the run metrics record the failed check and the Go version it ran with

#### Scenario: Opt-out run

- **WHEN** the operator runs `smoke --no-compile-cache` while recording
- **THEN** no compile cache statistics are recorded for its runs

#### Scenario: Rust statistics

- **WHEN** the run of `media-gfx/cadcraft-0.20.0` finishes with the compile cache on while recording
- **THEN** the run metrics for that run contain its Rust cache hits and misses
- **AND** the counts of uncacheable Rust compiles by reason, such as binaries and proc-macros

#### Scenario: Run without Rust

- **WHEN** a run that compiled no Rust finishes with the compile cache on while recording
- **THEN** its Rust cache hits and misses are recorded as zero
