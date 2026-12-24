# Spec Delta

## ADDED Requirements

### Requirement: cmake-language-server smoke formats a file

The `dev-util/cmake-language-server` definition SHALL include an offline `format` check, independent of its version check, that sends `PROJECT( x )` to the installed `cmake-format` on standard input. It SHALL pass only when the command exits `0` and prints `project(x)`.

#### Scenario: Formatter works

- **WHEN** the package is tested with default USE
- **THEN** the `format` check passes in native and prefix runs

#### Scenario: Formatter cannot start

- **WHEN** the `cmake-format` launcher names an interpreter that does not exist
- **THEN** the `format` check fails
- **AND** the `version` check is unaffected

### Requirement: cmake-language-server smoke runs a server session

The definition SHALL include an offline `session` check that sends the installed `cmake-language-server` one fixed exchange on standard input: initialize, complete `add_exec`, format `PROJECT( x )`, shut down and exit. It SHALL pass only when the server exits `0`, offers `add_executable`, and returns `project(x)`.

#### Scenario: Server uses cmake and cmake-format

- **WHEN** the package is tested with default USE
- **THEN** the `session` check passes in native and prefix runs

#### Scenario: Server finds no formatter

- **WHEN** `cmake-format` is not on `PATH` when the server starts
- **THEN** the `session` check fails

#### Scenario: Server cannot use cmake

- **WHEN** the server cannot read CMake's command list
- **THEN** the reply does not offer `add_executable` and the `session` check fails

### Requirement: cmake-language-server smoke finds stray bytecode

The definition SHALL include an offline `no-stray-bytecode` check. It SHALL fail, naming the files, when a `/usr/lib/python<version>` directory of the tested root holds bytecode for a different Python version. It SHALL also fail when it finds no such directory. The check SHALL NOT name a particular Python version.

#### Scenario: Build leaves the live tree alone

- **WHEN** the package was built and no bytecode for another version is present
- **THEN** the check passes

#### Scenario: Build wrote bytecode for the virtualenv's Python

- **WHEN** a prefix build left `python3.14/site-packages/packaging/__pycache__/version.cpython-313.pyc`
- **THEN** the check fails and its output names that file

#### Scenario: Nothing to search

- **WHEN** the tested root has no `/usr/lib/python<version>` directory
- **THEN** the check fails
