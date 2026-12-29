# prebuilt-package-layout Specification

## Purpose

Define where the overlay's prebuilt packages install their files, so that packages of the same kind share one layout and none uses a path that breaks the program.

## Requirements

### Requirement: Prebuilt desktop apps install under /opt

A prebuilt package that ships a desktop app as one self-contained directory SHALL install that directory at `${EPREFIX}/opt/<name>`, where `<name>` is the name of the app's command.

#### Scenario: Native install

- **WHEN** `dev-util/grok-bot-bin`, `dev-util/claude-desktop-bin` or `dev-util/kiro-ide-bin` is installed natively
- **THEN** the app's directory is `/opt/grok-bot`, `/opt/claude-desktop` or `/opt/kiro`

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

### Requirement: Layout follows from where a program finds its files

A prebuilt package SHALL install its programs in `${EPREFIX}/usr/bin`, and their runtime files in one folder of its own under `${EPREFIX}/usr/lib` or `${EPREFIX}/usr/libexec`, if the programs start from there and find those files unmodified. If they do not, the software is self-contained, and the package SHALL install all of it in `${EPREFIX}/opt/<name>` with its commands in `${EPREFIX}/usr/bin`. A program without runtime files SHALL NOT be installed under `/opt`.

#### Scenario: Single program file

- **WHEN** `dev-lang/bun-bin`, `dev-lang/deno-bin`, `dev-util/grok-build-bin` or `dev-util/claude-code-bin` is installed natively
- **THEN** its program is in `/usr/bin` and nothing of it is under `/opt`

#### Scenario: Program with a folder of its own

- **WHEN** `dev-util/kiro-cli-bin` or `net-analyzer/witen-warden-bin` is installed natively
- **THEN** its program is in `/usr/bin`
- **AND** its other files are in `/usr/lib/kiro-cli` or `/usr/libexec/witen-warden`

#### Scenario: Self-contained software

- **WHEN** a program does not start from `/usr/bin` with its other files in a folder under `/usr/lib`, as with `dev-util/claude-desktop-bin`, `dev-util/grok-bot-bin` and `dev-util/kiro-ide-bin`
- **THEN** the package installs all of it in `/opt/claude-desktop`, `/opt/grok-bot` or `/opt/kiro`, with its command in `/usr/bin`

#### Scenario: Program has to be told where its files are

- **WHEN** a program finds its files under `/usr/lib` only after a patch, or with an option or a variable that names their place
- **THEN** the software counts as self-contained and goes in `/opt/<name>`

#### Scenario: Few or many files

- **WHEN** one package has two files that must sit side by side, and another has a thousand files that its program finds in its folder under `/usr/lib`
- **THEN** the first goes in `/opt` and the second in `/usr`

### Requirement: A start script takes the command's name

When a command needs a script that prepares the program's start, the script SHALL be `${EPREFIX}/usr/bin/<command>`. The program SHALL then be in the package's folder under `${EPREFIX}/opt` if the software is self-contained, and otherwise in the package's own folder under `${EPREFIX}/usr/libexec`.

#### Scenario: Single program behind a script

- **WHEN** `dev-util/claude-code-bin` is installed in a Gentoo Prefix, where `claude` has to be a script that sets variables
- **THEN** the script is `${EPREFIX}/usr/bin/claude` and the program is in `${EPREFIX}/usr/libexec/claude-code-bin`

#### Scenario: Self-contained app behind a script

- **WHEN** `dev-util/grok-bot-bin` is installed in a Gentoo Prefix, where its command is a script
- **THEN** the script is `${EPREFIX}/usr/bin/grok-bot` and the program stays in `${EPREFIX}/opt/grok-bot`
