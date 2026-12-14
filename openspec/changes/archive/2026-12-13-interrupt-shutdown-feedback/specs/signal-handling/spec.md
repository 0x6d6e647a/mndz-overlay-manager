# Spec Delta

## ADDED Requirements

### Requirement: Stop signals share one press count

While `update` applies packages, Ctrl-C (SIGINT), SIGTERM and a terminal hangup that is not ignored SHALL count as presses toward one shared count. A hangup SHALL count once, however many hangup signals arrive. The first press SHALL stop the run as a termination signal does: units with uncommitted overlay changes are held, cleanup runs, and the command exits with status 130.

#### Scenario: Signals count together

- **WHEN** the terminal hangs up during package work and the process later receives SIGTERM
- **THEN** the SIGTERM counts as the second press and skips the remaining cleanup

#### Scenario: First press stops the run

- **WHEN** the operator presses Ctrl-C once while `dev-util/hk-2.13.0` is being gated
- **THEN** its smoke container is removed, it is held with reason `interrupted`, and the command exits with status 130

### Requirement: Second stop press skips cleanup

The second press SHALL skip the cleanup that has not finished: removing containers and images, and waiting for those removals. Units with uncommitted overlay changes SHALL still be held, and the command SHALL exit with status 130.

#### Scenario: Second Ctrl-C during container cleanup

- **WHEN** the operator presses Ctrl-C while `dev-util/hk-2.13.0` is being gated, and again while its smoke container is being removed
- **THEN** the program stops waiting for the container removal
- **AND** `dev-util/hk-2.13.0` is held with reason `interrupted` and `dev-util/hk` matches `HEAD`
- **AND** the command exits with status 130

### Requirement: Third stop press quits at once

The third press SHALL end the program with status 130 within a second, even while it waits on a shutdown step that cannot be interrupted. Units not yet held SHALL keep their overlay changes in place.

#### Scenario: Third press quits at once

- **WHEN** the operator presses Ctrl-C three times while `update` is stopping
- **THEN** the program exits with status 130 within a second of the third press
- **AND** units that were not yet held keep their overlay changes in place

#### Scenario: Third press while shutdown is stuck

- **WHEN** the program is waiting on a shutdown step that does not end, and a third stop signal arrives
- **THEN** the program exits with status 130 within a second

### Requirement: Each stop press is acknowledged

Each press SHALL print one line at once, on standard error. The line SHALL say what the program is doing and what another press will do. It SHALL stay visible after the activity panel clears. The third press's line SHALL say that overlay changes may be left in place and that the next run's dirty preflight names them.

#### Scenario: First Ctrl-C

- **WHEN** the operator presses Ctrl-C during package work
- **THEN** a line on standard error says the run is stopping and holding units in progress, that another press skips cleanup, and that a third press quits at once

#### Scenario: Second Ctrl-C

- **WHEN** the operator presses Ctrl-C a second time
- **THEN** a line says cleanup is being skipped while units are still held, and that another press quits at once and leaves overlay changes in place

### Requirement: Slow shutdown shows what it waits on

When the program has been stopping for more than 10 seconds, it SHALL show which shutdown step it is waiting on and how long that step has run, and keep both current until the program exits. With the activity panel, this SHALL appear in the panel. Without it, a line SHALL be written each time the step changes, and at least every 10 seconds while the same step continues.

#### Scenario: Container removal is slow

- **WHEN** a smoke container's removal is still running 12 seconds after the first Ctrl-C
- **THEN** the program shows that it is waiting on that container's removal and for how long

#### Scenario: Shutdown without a panel

- **WHEN** `update --no-progress` has been stopping for 25 seconds on one step
- **THEN** standard error has at least two lines naming that step and its age
