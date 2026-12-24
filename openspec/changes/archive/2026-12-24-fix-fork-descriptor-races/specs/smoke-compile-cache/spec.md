# Spec Delta

## MODIFIED Requirements

### Requirement: A package's compile cache is used by one run at a time

A run that uses the compile cache SHALL hold that package's cache for the whole run, whatever its smoke type, so two runs never use one package's cache at once, including runs from separate commands. A run that finds its package's cache held SHALL log that it is waiting for it and SHALL start when it is released.

#### Scenario: Two commands smoke the same package

- **WHEN** `update hk` is gating `dev-util/hk` and the operator starts `smoke hk` in another terminal
- **THEN** the `smoke` run logs that it is waiting for the `dev-util/hk` compile cache
- **AND** it starts after the gated run ends

#### Scenario: Native and prefix runs in two commands

- **WHEN** `update hk` is gating the native run of `dev-util/hk` and the operator starts `smoke --type prefix hk`
- **THEN** the prefix run waits for the `dev-util/hk` compile cache and starts after the native run ends

#### Scenario: Different packages run at once

- **WHEN** one command smokes `dev-util/hk` while another smokes `dev-util/usage`
- **THEN** neither run waits for the other's cache

#### Scenario: Next run after a release

- **WHEN** a command's native run of `dev-util/hk` ends while the command is starting programs for other packages, and no other run or reset holds the `dev-util/hk` compile cache
- **THEN** the command's prefix run of `dev-util/hk` starts without logging that it is waiting for that cache
