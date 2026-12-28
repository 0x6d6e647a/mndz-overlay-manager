# Spec Delta

## MODIFIED Requirements

### Requirement: grok-bot-bin smoke proves the binary loads

The `dev-util/grok-bot-bin` definition SHALL include an offline `loads` check, independent of its `files` check. It SHALL run the installed `/opt/grok-bot/grok-bot` directly, not the `grok-bot` command, with the dynamic loader in trace mode. It SHALL pass only when that exits `0` and its output reports no missing library and no missing symbol version.

#### Scenario: Binary uses a loader that can load it

- **WHEN** `dev-util/grok-bot-bin` is tested and the binary's interpreter resolves every library and symbol version it needs
- **THEN** the `loads` check passes in native and prefix runs

#### Scenario: Host loader in a prefix

- **WHEN** a prefix install's `/opt/grok-bot/grok-bot` still names the host's loader, whose glibc is too old and which cannot see the prefix's libraries
- **THEN** the `loads` check fails, reporting `not found`
- **AND** the `files` check is unaffected

#### Scenario: The command is a wrapper

- **WHEN** the installed `/usr/bin/grok-bot` is a shell wrapper
- **THEN** the `loads` check still traces `/opt/grok-bot/grok-bot` itself, not the shell

## ADDED Requirements

### Requirement: grok-bot-bin smoke opens a window and takes a link

The `dev-util/grok-bot-bin` definition SHALL include an offline `window` check that starts the installed command on a virtual display, without an account. It SHALL pass only when the app shows its main window, and a second `grok-bot` command given a `grokbot://` link exits `0` and hands the link to the running app. On a failure, it SHALL name the step that was not reached.

#### Scenario: App opens and takes the link

- **WHEN** a native or prefix run tests `dev-util/grok-bot-bin`
- **THEN** the main window appears, the running app reports the second instance, and `window` passes

#### Scenario: Link starts a separate app

- **WHEN** the second command does not reach the running app
- **THEN** `window` fails and names the link step

#### Scenario: App exits at startup

- **WHEN** the app exits before its window is shown
- **THEN** `window` fails without waiting for its full time limit

### Requirement: Desktop app smokes start with the setuid sandbox

The `dev-util/grok-bot-bin` and `dev-util/claude-desktop-bin` definitions SHALL enable the package's `suid` flag and include a `setuid-sandbox` check. A native run SHALL start the installed command with its user-namespace sandbox turned off, and SHALL pass only when the app shows its main window while a process of its installed `chrome-sandbox` runs. `claude-desktop-bin`'s check SHALL declare network, which its window needs; `grok-bot-bin`'s SHALL be offline.

#### Scenario: Helper works

- **WHEN** a native run tests either package and the installed helper is setuid root
- **THEN** the window appears, the helper is running, and `setuid-sandbox` passes

#### Scenario: Helper cannot be run

- **WHEN** the app cannot execute its helper, or the helper is not setuid root
- **THEN** the app exits and `setuid-sandbox` fails, showing the app's own message

#### Scenario: App ignores the setting

- **WHEN** a new release starts its sandbox through user namespaces anyway
- **THEN** `setuid-sandbox` fails and names the helper

### Requirement: Setuid sandbox check in a prefix

In a prefix run, `setuid-sandbox` SHALL NOT start the app, because the helper belongs to the prefix's owner and not to root. It SHALL pass only when the installed `chrome-sandbox` has mode `4755`.

#### Scenario: Prefix run

- **WHEN** a prefix run tests either package
- **THEN** `setuid-sandbox` passes when the helper's mode is `4755`, without starting the app

### Requirement: Desktop app smokes check the AppArmor profile

The `dev-util/grok-bot-bin` and `dev-util/claude-desktop-bin` definitions SHALL enable the package's `apparmor` flag and include an offline `apparmor-profile` check. It SHALL pass only when the installed profile attaches to the app's installed executable under `${EPREFIX}`. In a native run, `apparmor_parser` SHALL also accept the profile without loading it into the kernel.

#### Scenario: Valid profile

- **WHEN** a native run tests either package and the installed profile parses
- **THEN** `apparmor-profile` passes as the non-root check user

#### Scenario: Broken profile

- **WHEN** a new version ships a profile with a rule that `apparmor_parser` does not know
- **THEN** a native run's `apparmor-profile` fails and `update` does not publish that version

#### Scenario: Profile names another path

- **WHEN** the installed profile attaches to a path where the package installs no executable
- **THEN** `apparmor-profile` fails in native and prefix runs and names that path
