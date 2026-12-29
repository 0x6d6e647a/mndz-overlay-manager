# Spec Delta

## MODIFIED Requirements

### Requirement: Prebuilt desktop apps install under /opt

A prebuilt package that ships a desktop app as one self-contained directory SHALL install that directory at `${EPREFIX}/opt/<name>`, where `<name>` is the name of the app's command.

#### Scenario: Native install

- **WHEN** `dev-util/grok-bot-bin`, `dev-util/claude-desktop-bin` or `dev-util/kiro-ide-bin` is installed natively
- **THEN** the app's directory is `/opt/grok-bot`, `/opt/claude-desktop` or `/opt/kiro`

#### Scenario: Gentoo Prefix install

- **WHEN** `dev-util/grok-bot-bin` is installed in a Gentoo Prefix at `/home/prefix/gentoo`
- **THEN** the app's directory is `/home/prefix/gentoo/opt/grok-bot`
