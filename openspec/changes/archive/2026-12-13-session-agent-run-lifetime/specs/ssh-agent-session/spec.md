# Spec Delta

## ADDED Requirements

### Requirement: Owned agent keeps the key for the run

The program SHALL add the configured key to an agent it owns with no lifetime limit, so the key stays loaded until that agent stops with the run.

#### Scenario: Push late in a long run

- **WHEN** the program started an `ssh-agent`, added the configured key, and an overlay or assets push runs 20 hours later in the same run
- **THEN** the push uses the loaded key without a passphrase prompt

### Requirement: Owned agent stops however the process ends

If the program ends without its normal teardown after starting an `ssh-agent`, that agent SHALL exit within 15 seconds, so no orphaned agent keeps the key. This SHALL hold when the terminal closes, when the whole process group is killed, and when the program and its SSH supervisor are killed together. An agent the program reused is not affected.

#### Scenario: Closed terminal does not leave the owned agent

- **WHEN** the program has started an `ssh-agent` and loaded the configured key, and the operator closes the terminal it runs in
- **THEN** within 15 seconds that agent no longer holds the key

#### Scenario: Killed process group does not leave the owned agent

- **WHEN** the program has started an `ssh-agent` and loaded the configured key, and its whole process group is killed with SIGKILL
- **THEN** that agent exits within 15 seconds

#### Scenario: Program and supervisor killed together

- **WHEN** the program has started an `ssh-agent` and loaded the configured key, and the program and its SSH supervisor are both killed with SIGKILL, as `pkill -9 mndz-overlay-manager` does
- **THEN** that agent exits within 15 seconds
