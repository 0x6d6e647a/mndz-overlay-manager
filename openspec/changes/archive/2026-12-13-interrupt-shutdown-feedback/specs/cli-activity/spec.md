# Spec Delta

## ADDED Requirements

### Requirement: Panel header shows the run stopping

When `update` starts stopping during package work while the apply panel is drawing, the panel header SHALL say the run is stopping and what another press does. After a second press it SHALL say that cleanup is being skipped. When the run has been stopping for more than 10 seconds, the panel SHALL show the shutdown step it is waiting on and that step's age.

#### Scenario: Header after Ctrl-C

- **WHEN** the operator presses Ctrl-C while the `update` apply panel is drawing
- **THEN** the panel header says the run is stopping and that another press skips cleanup

#### Scenario: Waiting step shown on a slow stop

- **WHEN** the panel is in its stopping state and a container removal has run for 12 seconds
- **THEN** the panel shows that it is waiting on that container's removal and for how long

### Requirement: Panel rows show stop progress

While the run is stopping, each row that was running SHALL show `stopping` until its work has ended, then `holding` while its overlay changes are held, then a retained `held` row with reason `interrupted`. A row that was waiting and never started SHALL show that it was not started. No row SHALL keep a spinner for work that has stopped.

#### Scenario: Rows change after Ctrl-C

- **WHEN** the operator presses Ctrl-C while `dev-util/grok-bot-bin` is smoke testing and `dev-util/ralph` is waiting on `dev-util/bun-bin`
- **THEN** the `dev-util/grok-bot-bin` row shows `stopping`, then `holding`, then a retained `held` row
- **AND** the `dev-util/ralph` row shows that it was not started

### Requirement: Stop notices are written right away

A stop notice is the line printed for each Ctrl-C, SIGTERM or hangup during `update`'s package work. It SHALL be written to standard error right away, even while a panel is active. It SHALL be written above the panel without corrupting the panel frame, and SHALL remain in the terminal after the panel clears.

#### Scenario: Stop notice appears while the panel draws

- **WHEN** the operator presses Ctrl-C while the `update` apply panel is drawing
- **THEN** the stop notice appears on standard error before the panel clears
- **AND** the errors naming the held entries appear after the panel clears

## MODIFIED Requirements

### Requirement: Deferred logs during active indicators

While an activity indicator panel is active, the program SHALL NOT write persistent co-log messages to stderr immediately. Such messages SHALL be queued and emitted in order after the panel is cleared. Compact failure or warning text on the indicator row itself is allowed during the panel. Stop notices are the one exception (see "Stop notices are written right away").

#### Scenario: Warning appears after clear

- **WHEN** a package is unconfigured during an indicated `outdated` run
- **THEN** the full warning log line is written to stderr only after the multi-progress panel is cleared
