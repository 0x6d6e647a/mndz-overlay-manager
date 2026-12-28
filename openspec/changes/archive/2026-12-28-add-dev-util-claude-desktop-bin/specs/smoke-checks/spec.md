# Spec Delta

## ADDED Requirements

### Requirement: claude-desktop-bin smoke proves the binary and its loader

The `dev-util/claude-desktop-bin` definition SHALL include an offline `version` check, whose first line is the bare PV, and an offline `loads` check that runs `${EPREFIX}/opt/claude-desktop/claude-desktop` with the dynamic loader in trace mode. `loads` SHALL pass only when no library is missing and, in a prefix run, the loader is under `${EPREFIX}`.

#### Scenario: Native and prefix runs

- **WHEN** a native or prefix run tests `dev-util/claude-desktop-bin`
- **THEN** `version` and `loads` pass

#### Scenario: New release links another library

- **WHEN** a bumped release links a library that no dependency installs
- **THEN** `loads` fails and names the library

#### Scenario: Host loader in a prefix

- **WHEN** a prefix install's binary still names the host's loader
- **THEN** `loads` fails

### Requirement: claude-desktop-bin smoke opens a window and takes the sign-in link

The definition SHALL include a `window` check that declares network and starts the installed command on a virtual display, without an account. It SHALL pass only when the app shows its main window at the login page, and a second `claude-desktop` command given a `claude://` link exits `0` and hands the link to the running app. On a failure, it SHALL name the step that was not reached.

#### Scenario: App opens and takes the link

- **WHEN** a native or prefix run tests `dev-util/claude-desktop-bin`
- **THEN** the main window appears at the login page, the running app reports the second instance, and `window` passes

#### Scenario: Link starts a separate app

- **WHEN** the second command does not reach the running app
- **THEN** `window` fails and names the link step

#### Scenario: App exits at startup

- **WHEN** the app exits before its window is shown
- **THEN** `window` fails without waiting for its full time limit

### Requirement: claude-desktop-bin smoke proves the managed settings are read

In a native run, the `window` check SHALL also pass only when the app reports that it read `disableAutoUpdates` from the installed managed-settings file. In a prefix run, it SHALL NOT expect the setting.

#### Scenario: Upstream moves the settings file

- **WHEN** a new release no longer reads `/etc/claude-desktop/managed-settings.json`
- **THEN** a native run's `window` check fails and names the setting

#### Scenario: Prefix run

- **WHEN** a prefix run tests the package, which installs no managed-settings file there
- **THEN** `window` does not look for the setting

### Requirement: claude-desktop-bin smoke proves the Cowork parts

The definition SHALL set USE `cowork` and include an offline `cowork` check. It SHALL pass only when qemu boots the firmware at the path the app opens, using software emulation, when virtiofsd opens its socket, and when a trace of the app's start shows it finding qemu, the firmware and virtiofsd. In a prefix run, all three SHALL be under `${EPREFIX}`. The check SHALL NOT need `/dev/kvm`, `/dev/vhost-vsock`, an account or a VM image.

#### Scenario: Parts work without devices

- **WHEN** a native or prefix run tests the package in a container that has no KVM or vsock device
- **THEN** the firmware boots, virtiofsd listens, the app finds all three parts, and `cowork` passes

#### Scenario: Firmware format changes

- **WHEN** a qemu update ships the firmware in a format that does not open as a raw image
- **THEN** `cowork` fails and names the firmware

#### Scenario: Prefix app looks on the host

- **WHEN** a prefix install's app looks for virtiofsd at `/usr/libexec/virtiofsd` and not under `${EPREFIX}`
- **THEN** `cowork` fails

### Requirement: claude-desktop-bin smoke proves the signed release

The definition SHALL include a `signed-index` check that declares network. It SHALL pass only when Anthropic's `Release` file is signed by the key that `sec-keys/openpgp-keys-anthropic-claude-code` installs, both architectures' indexes match `Release`, and each architecture's `.deb` of the tested version matches both its index and its Manifest record. The arm64 `.deb` SHALL be downloaded by the check when the run did not install it.

#### Scenario: Release is genuine

- **WHEN** the published files are signed and the Manifest records the same downloads
- **THEN** `signed-index` passes and has verified both architectures

#### Scenario: Release signed by another key

- **WHEN** `Release` carries a valid signature by a key other than `31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE`
- **THEN** `signed-index` fails and names the expected fingerprint

#### Scenario: Manifest recorded a different file

- **WHEN** the Manifest's SHA-512 for the arm64 `.deb` differs from the file that the signed index describes
- **THEN** `signed-index` fails and names that file

## MODIFIED Requirements

### Requirement: Electron smokes start without a fontconfig error

The `dev-util/grok-bot-bin`, `dev-util/kiro-ide-bin` and `dev-util/claude-desktop-bin` definitions SHALL each include an offline `fonts` check that starts the installed command's GUI without a display (`grok-bot --version`, `kiro --verbose`, `claude-desktop --v=0`). The check SHALL pass only when the output reports the missing display, which shows that startup got past font setup, and contains no `Fontconfig error`. It SHALL NOT expect a particular exit status.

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
