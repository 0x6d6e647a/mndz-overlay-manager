# Spec Delta

## ADDED Requirements

### Requirement: Flicker-free panel frames

When activity indicators are enabled, each redraw of a multi-progress or sequential step-bar panel SHALL reach standard error as one atomic frame: delivered in a single write, and bracketed by synchronized-update markers so a supporting terminal presents it whole. Terminals that do not support synchronized updates SHALL be unaffected by the markers.

#### Scenario: A frame is one write

- **WHEN** indicators are enabled and a panel redraws a multi-row frame
- **THEN** the whole frame, including cursor movement and line erasure, is delivered to standard error in one write rather than character by character

#### Scenario: Frame is bracketed by synchronized-update markers

- **WHEN** a panel redraws
- **THEN** the frame begins with the synchronized-update begin marker and ends with the end marker, so no partially drawn frame is presented on a terminal that honors them

#### Scenario: Unsupported terminal ignores the markers

- **WHEN** the terminal does not implement synchronized updates
- **THEN** the panel renders and updates in place exactly as without the markers, with no stray visible characters

### Requirement: Cursor hidden while panel is live

While a multi-progress or sequential step-bar panel is drawing, the terminal cursor SHALL be hidden so redraw cursor movement is not visible. The cursor SHALL be shown again whenever the panel clears its band: phase end, pause for interactive UI, and teardown. Panel teardown on an exception path SHALL restore the cursor even if the panel owned no rows at that moment.

#### Scenario: Cursor does not travel across the panel

- **WHEN** indicators are enabled and a panel redraws repeatedly in a focused terminal
- **THEN** the cursor is hidden for the duration of each frame and is not drawn moving across the panel rows

#### Scenario: Cursor visible during interactive prompt

- **WHEN** the active panel is paused for an interactive prompt such as GPG unlock or SSH passphrase entry
- **THEN** the cursor is visible while the operator types, and the panel hides it again when it resumes drawing

#### Scenario: Cursor restored after normal completion

- **WHEN** a panel's phase completes and the panel clears
- **THEN** the cursor is visible at the terminal prompt or subsequent output

#### Scenario: Cursor restored when the phase body throws

- **WHEN** indicators are enabled and the phase body throws or the process receives SIGINT or SIGTERM during a live panel
- **THEN** panel teardown shows the cursor before the exception propagates, even if no frame had been drawn since the last clear

#### Scenario: No cursor sequences when indicators are off

- **WHEN** indicators are disabled by `--no-progress` or because standard error is not a terminal
- **THEN** no cursor-visibility or synchronized-update sequences are written
