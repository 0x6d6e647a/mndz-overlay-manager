# Spec Delta

## MODIFIED Requirements

### Requirement: Interrupted units are held

When `update` receives an interrupt or termination signal, or its terminal hangs up while hangups are not ignored, each unit with uncommitted overlay changes SHALL be held with reason `interrupted` before the program exits. A unit whose overlay commit already exists SHALL NOT be held. A second stop press SHALL NOT prevent holding. Only the third press, which exits at once, MAY leave a unit's overlay changes in place without holding it.

#### Scenario: Ctrl-C during a gated run

- **WHEN** the operator presses Ctrl-C while `dev-util/hk-2.13.0` is being gated
- **THEN** its smoke container is removed, it is held with reason `interrupted`, and `dev-util/hk` matches `HEAD`

#### Scenario: Terminal closed during a gated run

- **WHEN** the operator closes the terminal running `update` while `dev-util/hk-2.13.0` is being gated
- **THEN** its smoke container is removed, it is held with reason `interrupted`, and `dev-util/hk` matches `HEAD`

#### Scenario: Hangup ignored under nohup

- **WHEN** `update` was started under `nohup` and its terminal closes while `dev-util/hk-2.13.0` is being gated
- **THEN** `dev-util/hk-2.13.0` is not held because of the hangup and its gate continues

#### Scenario: Second Ctrl-C still holds

- **WHEN** the operator presses Ctrl-C twice while `dev-util/grok-bot-bin-1.11.1` and `dev-util/kiro-cli-bin-3.10.2` are being gated
- **THEN** both are held with reason `interrupted`
- **AND** `dev-util/grok-bot-bin` and `dev-util/kiro-cli-bin` match `HEAD`

#### Scenario: Abandoned shutdown leaves changes in place

- **WHEN** the operator presses Ctrl-C a third time before `dev-util/kiro-cli-bin-3.10.2` has been held
- **THEN** `dev-util/kiro-cli-bin` keeps its uncommitted overlay changes
- **AND** the next `update` that selects `dev-util/kiro-cli-bin` names it, leaves its files as they are, and exits with status `1`
