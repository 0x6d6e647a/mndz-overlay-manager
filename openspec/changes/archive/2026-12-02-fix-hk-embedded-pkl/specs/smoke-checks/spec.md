# Spec Delta

## ADDED Requirements

### Requirement: HK smoke validates bundled Pkl modules offline

The `dev-util/hk` definition SHALL include a check, independent of the version floor check, that validates a configuration amending `hk:/Config.pkl` and importing and using a builtin from `hk:/Builtins.pkl`. The check SHALL start from empty HK and Pkl caches, enable offline mode, and require `hk validate` to exit successfully and report the configuration valid.

#### Scenario: Build with embedded modules

- **WHEN** `dev-util/hk` is tested and its built-in Pkl modules are embedded
- **THEN** the embedded-module check passes without fetching any module

#### Scenario: Build without embedded modules

- **WHEN** `dev-util/hk` is tested and the installed `hk` reports its version but was built without its Pkl modules
- **THEN** the version check passes
- **AND** only the embedded-module check fails
