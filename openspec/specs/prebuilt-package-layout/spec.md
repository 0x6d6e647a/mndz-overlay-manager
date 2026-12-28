# prebuilt-package-layout Specification

## Purpose

Define where the overlay's prebuilt packages install their files, so that packages of the same kind share one layout and none uses a path that breaks the program.

## Requirements

### Requirement: Prebuilt desktop apps install under /opt

A prebuilt package that ships a desktop app as one self-contained directory SHALL install that directory at `${EPREFIX}/opt/<name>`, where `<name>` is the name of the app's command. `dev-util/kiro-ide-bin` is exempt: it installs at `/usr/share/kiro`.

#### Scenario: Native install

- **WHEN** `dev-util/grok-bot-bin` or `dev-util/claude-desktop-bin` is installed natively
- **THEN** the app's directory is `/opt/grok-bot` or `/opt/claude-desktop`

#### Scenario: Gentoo Prefix install

- **WHEN** `dev-util/grok-bot-bin` is installed in a Gentoo Prefix at `/home/prefix/gentoo`
- **THEN** the app's directory is `/home/prefix/gentoo/opt/grok-bot`

### Requirement: App directories have no spaces

The `<name>` of an app's directory under `/opt` SHALL contain only ASCII letters, digits, `.`, `_`, `+` and `-`, also when upstream's own directory name has other characters.

#### Scenario: Upstream directory has a space

- **WHEN** upstream's archive holds the app in `opt/Grok Bot`
- **THEN** the package installs it at `/opt/grok-bot`
- **AND** the app can run the helper programs in its own directory

### Requirement: Desktop apps start from /usr/bin

A prebuilt desktop app SHALL have a command at `${EPREFIX}/usr/bin/<name>` that starts it. Starting the app SHALL NOT need a `PATH` entry under `/opt`.

#### Scenario: Login shell without /opt/bin

- **WHEN** an operator whose shell has only `/bin` and `/usr/bin` in its `PATH` runs `grok-bot`
- **THEN** the app starts
