# Spec Delta

## ADDED Requirements

### Requirement: An unexpected error while ensuring is a failed ensure

When an unexpected error is raised while ensuring the materialize image or the node-gyp bootstrap image (for example `docker` cannot be started, or the image record cannot be read), the program SHALL report a failed ensure, with the consequences specified for any failed ensure. The message SHALL start with `failed to ensure materialize image:` and SHALL include the error text. An interrupt or cancellation SHALL NOT be reported as a failed ensure.

#### Scenario: Docker cannot be started

- **WHEN** a full-path unit needs an image and starting `docker` fails with an error instead of a non-zero exit
- **THEN** each full-path unit that waited on the image hard-fails
- **AND** each message starts with `failed to ensure materialize image:` and includes the error text
- **AND** packages that do not need the image continue

#### Scenario: Image record cannot be read

- **WHEN** reading the recorded image information fails with a file error while ensure runs
- **THEN** ensure reports a failed ensure whose message includes that error text
- **AND** the program does not abort with an uncaught file exception

#### Scenario: bun-bin still commits after an unexpected ensure error

- **WHEN** bun-bin rename, Manifest, egencache, and gate succeeded and ensure then raises an unexpected error
- **THEN** the program still creates the bun-bin signed overlay commit
- **AND** the full-path units hard-fail as specified for failed ensure

#### Scenario: Withheld consumer does not retry a raised ensure

- **WHEN** the first ensure of the run raised an unexpected error and bun-bin then commits
- **THEN** a withheld Bun consumer that needs an image hard-fails with that ensure failure
- **AND** the program does not run ensure again for that consumer

#### Scenario: Node-gyp bootstrap raises

- **WHEN** the node-gyp bootstrap image step raises an unexpected error
- **THEN** node-gyp hard-fails with a message that starts with `failed to ensure materialize image:`
- **AND** the update does not abort with an uncaught exception

#### Scenario: An interrupt is not a failed ensure

- **WHEN** the operator interrupts `update` while ensure is running
- **THEN** the update stops as specified for an interrupt
- **AND** no unit is reported as having a failed ensure
