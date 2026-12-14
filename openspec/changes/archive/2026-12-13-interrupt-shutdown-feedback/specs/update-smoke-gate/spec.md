# Spec Delta

## ADDED Requirements

### Requirement: Gate session closes when its work ends

The command's gate session SHALL close once the package work that uses it has ended, however that work ended: by finishing, by failing, or by an interrupt. This SHALL hold even while the session's setup is still running. An interrupt during setup SHALL stop the setup step and SHALL NOT leave the program waiting on the session.

#### Scenario: Interrupt while the compile cache is prepared

- **WHEN** `update` receives SIGTERM while its gate session is preparing the compile cache
- **THEN** the compile-cache step stops and the gate session closes
- **AND** its tree snapshot is removed unless a second press skipped cleanup
- **AND** units with uncommitted overlay changes are held and the command exits with status 130 within the usual shutdown time

#### Scenario: Interrupt while the snapshot is taken

- **WHEN** the operator presses Ctrl-C while `update` is taking the tree snapshot
- **THEN** the program does not wait for the snapshot to be used, and exits with status 130 after holding units with uncommitted overlay changes
