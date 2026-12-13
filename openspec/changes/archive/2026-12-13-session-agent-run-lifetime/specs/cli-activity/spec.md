# Spec Delta

## ADDED Requirements

### Requirement: Panel stops after a terminal hangup

After the terminal hangs up, the activity panel SHALL stop drawing and SHALL write no frames or terminal control sequences, so output kept after the hangup contains only messages.

#### Scenario: Terminal closes while the panel is live

- **WHEN** the terminal closes while the `update` apply panel is drawing
- **THEN** `hangup.log` for that run contains no panel frames and no cursor or screen control sequences
