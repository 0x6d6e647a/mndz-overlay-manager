# Spec Delta

## MODIFIED Requirements

### Requirement: Interrupted units are held

When `update` receives an interrupt or termination signal, or its terminal hangs up while hangups are not ignored, each unit with uncommitted overlay changes SHALL be held with reason `interrupted` before the program exits. A unit whose overlay commit already exists SHALL NOT be held.

#### Scenario: Ctrl-C during a gated run

- **WHEN** the operator presses Ctrl-C while `dev-util/hk-2.13.0` is being gated
- **THEN** its smoke container is removed, it is held with reason `interrupted`, and `dev-util/hk` matches `HEAD`

#### Scenario: Terminal closed during a gated run

- **WHEN** the operator closes the terminal running `update` while `dev-util/hk-2.13.0` is being gated
- **THEN** its smoke container is removed, it is held with reason `interrupted`, and `dev-util/hk` matches `HEAD`

#### Scenario: Hangup ignored under nohup

- **WHEN** `update` was started under `nohup` and its terminal closes while `dev-util/hk-2.13.0` is being gated
- **THEN** `dev-util/hk-2.13.0` is not held because of the hangup and its gate continues
