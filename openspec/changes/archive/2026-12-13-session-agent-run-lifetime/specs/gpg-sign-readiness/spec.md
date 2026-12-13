# Spec Delta

## ADDED Requirements

### Requirement: Unlocked key stays unlocked for the run

A passphrase cached in the session agent SHALL stay cached for as long as the signing process runs. The session agent's idle and maximum cache lifetimes SHALL both be 2147483647 seconds, the largest value the agent handles correctly; a larger value can turn caching off. The lifetime SHALL NOT be configurable.

#### Scenario: Commit more than 8 hours after unlock

- **WHEN** `update` unlocks the signing key before package work and a signed commit happens 9 hours later in the same run
- **THEN** that commit does not prompt for the passphrase

#### Scenario: Long gap between commits

- **WHEN** 10 hours pass between two signed commits in one `update` run
- **THEN** the second commit does not prompt for the passphrase

### Requirement: Mid-run unlock alerts the operator

When the session cache is cold at a signed commit after package work has started, the program SHALL ring the terminal bell and, when a desktop notification can be shown, show one saying a GPG passphrase is needed. The unlock before package work SHALL NOT alert. A failed alert SHALL NOT fail or delay the unlock.

#### Scenario: Prompt during package work alerts

- **WHEN** a signed commit finds the session cache cold after package work has started
- **THEN** the terminal bell rings and a desktop notification says a GPG passphrase is needed
- **AND** the passphrase prompt opens

#### Scenario: Start-of-run unlock does not alert

- **WHEN** `update` unlocks the signing key before package work starts
- **THEN** no bell rings and no desktop notification is shown

#### Scenario: No desktop notification available

- **WHEN** a mid-run prompt opens and no desktop notification can be shown
- **THEN** the terminal bell still rings and the prompt still opens

### Requirement: Alert repeats until the prompt is answered

While a mid-run passphrase prompt is open, the program SHALL repeat the bell and the desktop notification every 5 minutes. Each notification SHALL replace the previous one instead of adding another. Alerts SHALL stop as soon as the prompt is answered or fails.

#### Scenario: Operator returns after 20 minutes

- **WHEN** a mid-run prompt stays open for 20 minutes before the operator answers it
- **THEN** the bell rings when the prompt opens and again at 5, 10, 15 and 20 minutes
- **AND** at most one notification for that prompt is shown at a time
- **AND** no further alert follows the answer

### Requirement: Session agent stops however the process ends

If the signing process ends without its normal teardown, the session agent SHALL exit within 15 seconds, so no orphaned agent keeps the passphrase. This SHALL hold when the terminal closes, when the whole process group is killed, and when the process and its session supervisor are killed together.

#### Scenario: Closed terminal does not leave the agent

- **WHEN** `update` has unlocked the session agent and the operator closes the terminal it runs in
- **THEN** within 15 seconds no session agent holds the passphrase

#### Scenario: Killed process group does not leave the agent

- **WHEN** the whole process group of `update` is killed with SIGKILL after the session agent was unlocked
- **THEN** the session agent exits within 15 seconds

#### Scenario: Program and supervisor killed together

- **WHEN** `update` and its session supervisor are both killed with SIGKILL after the session agent was unlocked, as `pkill -9 mndz-overlay-manager` does
- **THEN** the session agent exits within 15 seconds
