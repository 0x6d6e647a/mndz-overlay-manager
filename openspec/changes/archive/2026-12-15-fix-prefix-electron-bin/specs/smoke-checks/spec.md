# Spec Delta

## ADDED Requirements

### Requirement: grok-bot-bin smoke proves the binary loads

The `dev-util/grok-bot-bin` definition SHALL include an offline `loads` check, independent of its `files` check. It SHALL run the installed `/opt/Grok Bot/grok-bot` directly, not the `grok-bot` command, with the dynamic loader in trace mode. It SHALL pass only when that exits `0` and its output reports no missing library and no missing symbol version.

#### Scenario: Binary uses a loader that can load it

- **WHEN** `dev-util/grok-bot-bin` is tested and the binary's interpreter resolves every library and symbol version it needs
- **THEN** the `loads` check passes in native and prefix runs

#### Scenario: Host loader in a prefix

- **WHEN** a prefix install's `/opt/Grok Bot/grok-bot` still names the host's loader, whose glibc is too old and which cannot see the prefix's libraries
- **THEN** the `loads` check fails, reporting `not found`
- **AND** the `files` check is unaffected

#### Scenario: The command is a wrapper

- **WHEN** the installed `/usr/bin/grok-bot` is a shell wrapper
- **THEN** the `loads` check still traces `/opt/Grok Bot/grok-bot` itself, not the shell

### Requirement: kiro-ide-bin smoke proves Kiro reads the installed policy

The `dev-util/kiro-ide-bin` definition SHALL install strace as an extra atom and SHALL include an offline `policy` check, independent of its `version` check. The check SHALL trace `kiro --list-extensions` and SHALL pass only when the command exits `0` and the trace shows `${EPREFIX}/etc/kiro/policy.json` opened successfully. In a prefix run, the trace SHALL also show no access to the host's `/etc/kiro` other than `managed-settings.json`.

#### Scenario: Installed policy is read

- **WHEN** `dev-util/kiro-ide-bin` is tested and `kiro --list-extensions` opens the policy file the package installed
- **THEN** the `policy` check passes in native and prefix runs

#### Scenario: Prefix install reads the host path

- **WHEN** a prefix install's Kiro opens `/etc/kiro/policy.json` instead of the file under `EPREFIX`
- **THEN** the `policy` check fails
- **AND** the `version` check is unaffected

#### Scenario: Policy file missing

- **WHEN** the trace shows the policy path under `EPREFIX` but the open fails
- **THEN** the `policy` check fails

#### Scenario: Host managed settings path in a prefix

- **WHEN** a prefix run's trace opens the policy file under `EPREFIX` and also tries the host's `/etc/kiro/managed-settings.json`, which Kiro hardcodes and the package does not install
- **THEN** the `policy` check passes
- **AND** an access to any other path under the host's `/etc/kiro` fails the check

### Requirement: Electron smokes start without a fontconfig error

The `dev-util/grok-bot-bin` and `dev-util/kiro-ide-bin` definitions SHALL each include an offline `fonts` check that starts the installed command's GUI without a display (`grok-bot --version`, `kiro --verbose`). The check SHALL pass only when the output reports the missing display, which shows that startup got past font setup, and contains no `Fontconfig error`. It SHALL NOT expect a particular exit status.

#### Scenario: Fontconfig finds a configuration

- **WHEN** a package is tested and its GUI reaches the display check after loading a fontconfig configuration
- **THEN** the `fonts` check passes in native and prefix runs, whatever the exit status

#### Scenario: Prefix without the wrapper

- **WHEN** a prefix install starts Electron without `FONTCONFIG_PATH` on a host that has no `/etc/fonts`
- **THEN** the output contains `Fontconfig error` and the `fonts` check fails
- **AND** the package's other checks are unaffected

#### Scenario: Startup stops before font setup

- **WHEN** the GUI exits before reporting the missing display
- **THEN** the `fonts` check fails
