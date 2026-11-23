# Spec Delta

## ADDED Requirements

### Requirement: An unexpected failure during apply ends the update

When an unexpected error is raised during apply and the program does not report it as a unit hard-fail or a failed ensure, the program SHALL end the update with that error. It SHALL NOT keep waiting for packages that can no longer be admitted, and it SHALL NOT report success.

#### Scenario: Delayed bun-bin commit raises while consumers wait

- **WHEN** the delayed bun-bin signed commit raises an unexpected error while a Bun consumer is withheld and an independent package is still running
- **THEN** the update ends promptly with that error
- **AND** the program does not wait for the withheld consumer or the independent package to finish

#### Scenario: Unexpected error in one package's apply

- **WHEN** an unexpected error is raised during one package's apply and other packages are waiting for work
- **THEN** the update ends promptly with that error
- **AND** the program does not report the run as successful

#### Scenario: Reported failures are not affected

- **WHEN** a unit hard-fails with a message, or ensure fails with a message
- **THEN** the update continues for independent packages as already specified
- **AND** this requirement does not end the update
