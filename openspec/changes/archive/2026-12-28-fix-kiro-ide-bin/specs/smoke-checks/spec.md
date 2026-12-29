# Spec Delta

## ADDED Requirements

### Requirement: Desktop app smokes open links through the menu entry

The `window` checks of `dev-util/grok-bot-bin`, `dev-util/claude-desktop-bin` and `dev-util/kiro-ide-bin` SHALL open their link with a desktop launcher that finds the app through the installed menu entries, natively and in a prefix. They SHALL NOT hand the link to the app's command. The link step SHALL pass only when the running app reports that it received the link; a report of a second start alone SHALL NOT pass it.

#### Scenario: Entry carries the link

- **WHEN** the installed entry for the scheme starts the app's command with the link
- **THEN** the running app reports the link and the link step passes

#### Scenario: Entry drops the link

- **WHEN** the installed entry for the scheme starts the app's command without the link, for example with a placeholder that only carries files
- **THEN** `window` fails and names the link step

#### Scenario: No entry is registered

- **WHEN** no installed entry handles the scheme, or the package did not refresh the desktop's list of link handlers
- **THEN** `window` fails, names the link step, and shows the launcher's message

### Requirement: Desktop app smokes open a lost link again

An app can lose a link that arrives while its page loads. When a running app does not report the link, the link step SHALL open it again, up to three times in all. It SHALL NOT open the link again after the app has exited.

#### Scenario: App loses an early link

- **WHEN** the app loses the first link because its page is still loading, and reports the next one
- **THEN** the link step passes

#### Scenario: App exits after the link

- **WHEN** the app exits after the first link without reporting it
- **THEN** `window` fails, names the link step, and does not start the app again

### Requirement: kiro-ide-bin smoke opens a window and takes a link

The `dev-util/kiro-ide-bin` definition SHALL include an offline `window` check that starts the installed command on a virtual display, without an account. It SHALL pass only when the app reports that its main window is ready, and a `kiro://` link opened through the installed menu entry reaches the running app. On a failure, it SHALL name the step that was not reached.

#### Scenario: App opens and takes the link

- **WHEN** a native or prefix run tests `dev-util/kiro-ide-bin`
- **THEN** the main window becomes ready, the running app reports the link, and `window` passes

#### Scenario: App exits at startup

- **WHEN** the app exits before its window is ready
- **THEN** `window` fails without waiting for its full time limit

## MODIFIED Requirements

### Requirement: claude-desktop-bin smoke opens a window and takes the sign-in link

The definition SHALL include a `window` check that declares network and starts the installed command on a virtual display, without an account. It SHALL pass only when the app shows its main window at the login page, and a `claude://` link opened through the installed menu entry reaches the running app. On a failure, it SHALL name the step that was not reached.

#### Scenario: App opens and takes the link

- **WHEN** a native or prefix run tests `dev-util/claude-desktop-bin`
- **THEN** the main window appears at the login page, the running app reports the link, and `window` passes

#### Scenario: Link starts a separate app

- **WHEN** the link does not reach the running app
- **THEN** `window` fails and names the link step

#### Scenario: App exits at startup

- **WHEN** the app exits before its window is shown
- **THEN** `window` fails without waiting for its full time limit

### Requirement: grok-bot-bin smoke opens a window and takes a link

The `dev-util/grok-bot-bin` definition SHALL include an offline `window` check that starts the installed command on a virtual display, without an account. It SHALL pass only when the app shows its main window, and a `grokbot://` link opened through the installed menu entry reaches the running app. On a failure, it SHALL name the step that was not reached.

#### Scenario: App opens and takes the link

- **WHEN** a native or prefix run tests `dev-util/grok-bot-bin`
- **THEN** the main window appears, the running app reports the link, and `window` passes

#### Scenario: Link starts a separate app

- **WHEN** the link does not reach the running app
- **THEN** `window` fails and names the link step

#### Scenario: App exits at startup

- **WHEN** the app exits before its window is shown
- **THEN** `window` fails without waiting for its full time limit

### Requirement: Desktop app smokes start with the setuid sandbox

The `dev-util/grok-bot-bin`, `dev-util/claude-desktop-bin` and `dev-util/kiro-ide-bin` definitions SHALL enable the package's `suid` flag and include a `setuid-sandbox` check. A native run SHALL start the installed command with its user-namespace sandbox turned off, and SHALL pass only when the app shows its main window while a process of its installed `chrome-sandbox` runs. `claude-desktop-bin`'s check SHALL declare network, which its window needs; the other two SHALL be offline.

#### Scenario: Helper works

- **WHEN** a native run tests one of these packages and the installed helper is setuid root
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

- **WHEN** a prefix run tests a package whose definition has `setuid-sandbox`
- **THEN** `setuid-sandbox` passes when the helper's mode is `4755`, without starting the app

### Requirement: Desktop app smokes check the AppArmor profile

The `dev-util/grok-bot-bin`, `dev-util/claude-desktop-bin` and `dev-util/kiro-ide-bin` definitions SHALL enable the package's `apparmor` flag and include an offline `apparmor-profile` check. It SHALL pass only when the installed profile attaches to the app's installed executable under `${EPREFIX}`. In a native run, `apparmor_parser` SHALL also accept the profile without loading it into the kernel.

#### Scenario: Valid profile

- **WHEN** a native run tests one of these packages and the installed profile parses
- **THEN** `apparmor-profile` passes as the non-root check user

#### Scenario: Broken profile

- **WHEN** a new version ships a profile with a rule that `apparmor_parser` does not know
- **THEN** a native run's `apparmor-profile` fails and `update` does not publish that version

#### Scenario: Profile names another path

- **WHEN** the installed profile attaches to a path where the package installs no executable
- **THEN** `apparmor-profile` fails in native and prefix runs and names that path
