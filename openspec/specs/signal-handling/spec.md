# signal-handling Specification

## Purpose

How the program responds when its terminal hangs up: which work stops cleanly, how a hangup that was already ignored at startup stays ignored, and where output goes once the terminal is gone.

## Requirements

### Requirement: Terminal hangup during package work stops like a termination signal

When `update`'s terminal hangs up while it applies packages, the program SHALL stop the same way it does on SIGTERM: units with uncommitted overlay changes are held, the session agents are stopped, and the command exits with status 130.

#### Scenario: Terminal closed during package work

- **WHEN** `update` is applying packages and the operator closes the terminal window it runs in
- **THEN** each unit with uncommitted overlay changes is held with reason `interrupted`
- **AND** no GPG or SSH session agent started by the run is left running
- **AND** the command exits with status 130

#### Scenario: Hangup signal sent to the process

- **WHEN** SIGHUP is sent to the `update` process while it applies packages
- **THEN** the run stops as it does for SIGTERM, holding units with uncommitted overlay changes and exiting with status 130

### Requirement: An ignored hangup stays ignored

If SIGHUP is already ignored when the program starts, as it is under `nohup`, the program SHALL keep ignoring it, and a terminal hangup SHALL NOT stop the run.

#### Scenario: Run started under nohup

- **WHEN** the operator starts `update` under `nohup` and closes the terminal while packages are being applied
- **THEN** the run continues and finishes as if the terminal were still open

### Requirement: Output after a hangup goes to a log

After a hangup, everything the program, and any child process it starts afterwards, would write to standard output or standard error SHALL go to `hangup.log` in the run's metrics directory, or be discarded when the run is not recorded. A failed write to the closed terminal SHALL NOT stop the program from holding units or exiting.

#### Scenario: Held-entry error kept after the terminal closes

- **WHEN** the terminal closes while unit `dev-util/hk-2.13.0` has uncommitted overlay changes
- **THEN** `hangup.log` in that run's metrics directory contains the error naming the held entry of `dev-util/hk-2.13.0`

#### Scenario: Hangup without run metrics

- **WHEN** `update --no-metrics` is applying packages and its terminal closes
- **THEN** output after the hangup is discarded
- **AND** units with uncommitted overlay changes are still held and the command exits with status 130
