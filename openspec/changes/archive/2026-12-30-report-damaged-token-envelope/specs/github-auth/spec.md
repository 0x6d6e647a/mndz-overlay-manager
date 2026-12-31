# Spec Delta

## ADDED Requirements

### Requirement: Visible envelope damage is reported before the password prompt

When a run needs the token from the config envelope, the program SHALL check the envelope before it looks for a terminal and before it asks for the wrap password. An envelope that is cut off, contains invalid characters, or has encryption settings that the program does not write SHALL end the command with an error and exit status `1`. The program SHALL NOT prompt and SHALL NOT start the key derivation for it. It SHALL NOT check an envelope that the run does not need.

#### Scenario: Damaged encryption settings

- **WHEN** one of the first 12 characters after `mndz1.` differs from what the program wrote, and `outdated`, `update` or `rebuild` needs the token from the config
- **THEN** the program logs an error that the `github-token` is damaged and exits with status `1`
- **AND** it does not prompt for the wrap password
- **AND** the time and memory it uses do not depend on the damaged numbers

#### Scenario: Envelope is cut off

- **WHEN** the envelope is too short to contain all of its fixed parts, or has a length that no complete envelope can have, and the run needs the token from the config
- **THEN** the program logs an error that the `github-token` is damaged because it is cut off
- **AND** it exits with status `1` without a prompt

#### Scenario: Invalid character in the envelope

- **WHEN** the envelope contains a character that the program never writes, such as a space or `+`, and the run needs the token from the config
- **THEN** the program logs an error that the `github-token` is damaged because it contains invalid characters
- **AND** it exits with status `1` without a prompt

#### Scenario: Damaged envelope without a terminal

- **WHEN** the envelope is visibly damaged, the run needs the token from the config, and no controlling TTY is available
- **THEN** the error reports the damage, not the missing terminal

#### Scenario: Damaged envelope that the run does not need

- **WHEN** the envelope is damaged and `GITHUB_TOKEN` is set, or the command is `list`, or every `api.github.com` read of an `outdated` run is a valid check-cache hit
- **THEN** the program does not report the damage
- **AND** the damage does not change the exit status

### Requirement: Envelope errors name the key and the repair

When the config envelope cannot be opened, the error SHALL name the `github-token` key of the config file and SHALL name `github-token --force` as the repair. An error before the prompt SHALL give the reason. An error after the prompt SHALL name both possible causes: a wrong wrap password and a damaged envelope. No such error SHALL contain a part of the envelope, the token or the wrap password.

#### Scenario: Damage that only the password reveals

- **WHEN** a character after the encryption settings is replaced by another valid one, so that the envelope decodes to different content, or only its end is missing and the rest still has a possible length, and the operator enters the right wrap password
- **THEN** the error says that the wrap password is wrong or the `github-token` is damaged
- **AND** it names `github-token --force`
- **AND** the program exits with status `1`

#### Scenario: Wrong wrap password

- **WHEN** the envelope is undamaged and the operator enters a wrong wrap password
- **THEN** the program logs the same error as for damage that only the password reveals

#### Scenario: Error shows nothing of the envelope

- **WHEN** any of these errors is logged
- **THEN** it contains no part of the envelope after `mndz1.`, no wrap password and no token

#### Scenario: Repair with force

- **WHEN** the envelope is damaged and the operator runs `github-token --force` with a valid fine-grained PAT and a new wrap password
- **THEN** the damaged envelope is replaced
- **AND** the next run that needs the token opens the new envelope with that password
