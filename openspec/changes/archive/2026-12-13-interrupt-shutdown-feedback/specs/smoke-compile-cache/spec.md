# Spec Delta

## MODIFIED Requirements

### Requirement: Cleanup failure disables the cache for the command

When preparing or cleaning the compile cache fails, `smoke` SHALL log a warning naming the cause and SHALL run every run of that command as if `--no-compile-cache` had been given. An interrupt, termination or cancellation that arrives while the cache is being prepared or cleaned SHALL NOT count as a failure. The command, or the `update` gate session preparing the cache, SHALL stop without logging a compile-cache warning and SHALL NOT start any run.

#### Scenario: Helper container fails

- **WHEN** the container that cleans the compile cache exits non-zero
- **THEN** `smoke` logs a warning and the runs proceed without a compile cache

#### Scenario: Ctrl-C while the cache is prepared

- **WHEN** the operator presses Ctrl-C while `smoke crush` is preparing the compile cache
- **THEN** no `running without the compile cache` warning is logged
- **AND** no smoke run starts and the command exits with status 130
