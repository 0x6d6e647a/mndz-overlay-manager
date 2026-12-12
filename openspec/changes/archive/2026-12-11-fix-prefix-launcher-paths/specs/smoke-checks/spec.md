# Spec Delta

## ADDED Requirements

### Requirement: node-gyp smoke configures an addon with the wrapper defaults

The `dev-build/node-gyp` definition SHALL include an offline check, independent of its version check, that runs the installed `node-gyp configure` on a minimal addon with `npm_config_nodedir`, `npm_config_python` and `PYTHON` unset. The check SHALL pass only when the command exits `0` and generates the addon's build configuration.

#### Scenario: Defaults resolve

- **WHEN** `dev-build/node-gyp` is tested and the wrapper's nodedir and python defaults name the installed Node headers and Python
- **THEN** the configure check passes in native and prefix runs

#### Scenario: Unprefixed defaults

- **WHEN** a prefix install's wrapper defaults nodedir to a host `/usr` that has no Node headers
- **THEN** the configure check fails
- **AND** the version check is unaffected

#### Scenario: No network

- **WHEN** the configure check runs
- **THEN** it does not attach the network and does not download Node headers
