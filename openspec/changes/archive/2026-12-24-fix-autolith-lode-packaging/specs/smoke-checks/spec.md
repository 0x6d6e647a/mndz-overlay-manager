# Spec Delta

## ADDED Requirements

### Requirement: autolith smoke activates lodes

The `dev-util/autolith` definition SHALL include an offline `lodes` check, run with fresh user state. From 0.79.0 it SHALL pass only when the installed Autolith activates every lode packaged under its share and one lode written by the check. It SHALL judge each lode by its reported status, not by the exit status of the session that activated it. Below 0.79.0 the check SHALL pass without activating anything.

#### Scenario: Every lode activates

- **WHEN** 0.79.0 is tested and each packaged lode and the check's own lode become active
- **THEN** the `lodes` check passes in native and prefix runs

#### Scenario: One lode fails

- **WHEN** one packaged lode fails to activate and the session still exits `0`
- **THEN** only the `lodes` check fails, and its output names the lode and the error

#### Scenario: Packaged lodes are missing

- **WHEN** a version from 0.79.0 is installed without any packaged lode
- **THEN** the `lodes` check fails

#### Scenario: Version without packaged lodes

- **WHEN** `dev-util/autolith-0.71.1-r3` is tested
- **THEN** the `lodes` check passes
