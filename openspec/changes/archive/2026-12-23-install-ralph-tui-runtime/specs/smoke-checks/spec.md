# Spec Delta

## ADDED Requirements

### Requirement: ralph-tui smoke proves the installed files are used

The `dev-util/ralph-tui` definition SHALL keep its `version` check and SHALL add two offline checks. `skills` SHALL run `ralph-tui skills list` and pass only when it exits `0` and lists `ralph-tui-prd`. `info` SHALL run `ralph-tui info` and pass only when it exits `0` and prints the installed PV.

#### Scenario: Complete install

- **WHEN** a native or prefix run tests `dev-util/ralph-tui` with its skills and `package.json` installed
- **THEN** `version`, `skills` and `info` pass without network

#### Scenario: Only the program file is installed

- **WHEN** the runtime modules resolve but the bundled skills and `package.json` are missing
- **THEN** `version` passes
- **AND** `skills` and `info` fail

### Requirement: ralph-tui smoke draws the interface

The `dev-util/ralph-tui` definition SHALL include an offline `tui` check that starts the interface in a pseudo-terminal with the bundled `dracula` theme and a throwaway home directory. It SHALL pass only when the start screen is drawn and no theme error is printed. The check stops the program itself, so the program's exit status SHALL NOT decide the result.

#### Scenario: Interface starts

- **WHEN** a native or prefix run tests `dev-util/ralph-tui` with its UI library and themes installed
- **THEN** the `tui` check passes

#### Scenario: UI library cannot load

- **WHEN** the installed `libopentui.so` is not a loadable library
- **THEN** `version` passes and `tui` fails

#### Scenario: Themes are missing

- **WHEN** the bundled themes are not installed
- **THEN** the `tui` check fails
