# Spec Delta

## ADDED Requirements

### Requirement: Opencode smoke finds files with the system ripgrep

The `dev-util/opencode` definition SHALL include a check, independent of the version floor check, that creates a file in a directory outside any Git repository and searches that directory for it through the installed `opencode`. The check SHALL pass only when the command exits `0` and its result lists the file. The check SHALL run without network, credentials, or a model provider, and SHALL leave no opencode server running.

#### Scenario: System ripgrep is found

- **WHEN** `dev-util/opencode` is tested with `rg` on `PATH`
- **THEN** the search check passes and its result lists the created file

#### Scenario: Ripgrep is missing

- **WHEN** the installed `opencode` has no embedded ripgrep and `rg` is not on `PATH`
- **THEN** the version check passes
- **AND** only the search check fails
