# Spec Delta

## ADDED Requirements

### Requirement: README documents the session agents

`README.md` SHALL document the GPG and SSH session agents in one section, covering:
- one passphrase prompt per run, with the key staying unlocked for the whole run;
- agents that stop with the run however it ends, including a closed terminal;
- how a hangup stops `update` (held units, `hangup.log`, `nohup`);
- the repeating alert for a prompt that opens mid-run.

#### Scenario: Operator checks what closing the terminal does

- **WHEN** an operator reads the session-agent section of `README.md`
- **THEN** it states that closing the terminal stops both session agents and holds the units in flight
- **AND** it states that a run started under `nohup` keeps running

#### Scenario: Operator checks how often to expect a prompt

- **WHEN** an operator reads the session-agent section of `README.md`
- **THEN** it states that the GPG passphrase is asked for once per run
- **AND** it describes the bell and desktop notification for a prompt that opens after package work started
