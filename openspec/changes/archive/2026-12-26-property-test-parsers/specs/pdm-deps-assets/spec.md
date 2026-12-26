# Spec Delta

## ADDED Requirements

### Requirement: Pdm build requirements are read as TOML

The packer SHALL read `build-system.requires` of the project and of each packed sdist by the rules of TOML, whatever form the table has. A `pyproject.toml` that is not valid TOML, or whose build-system table has no list of strings under `requires`, SHALL fail packing with an error that names the project or the distribution.

#### Scenario: Inline table

- **WHEN** a packed sdist has `build-system = { requires = ["flit_core"] }`
- **THEN** the deps tarball contains a `flit_core` artifact

#### Scenario: Broken file

- **WHEN** the `pyproject.toml` of a packed sdist is not valid TOML
- **THEN** packing fails with an error that names the distribution

### Requirement: Terminal styling does not change the selection

The distributions that the program reads from pdm's report SHALL be the same whether or not pdm styles its output with colours or markup.

#### Scenario: Coloured report

- **WHEN** pdm prints the name `requests` with terminal colour codes around it
- **THEN** the program selects `requests` with the reported version

### Requirement: A build backend supports the slot's Python version

A release of an unlocked build backend SHALL support the chosen slot when its `requires-python` admits the Python version that stands for the slot: the newest version with a bare keyword on any arch, or the newest keyworded version when the slot has no bare keyword or was recorded as a tilde-only slot.

#### Scenario: Backend excludes one patch release

- **WHEN** the newest final release of a backend has `requires-python` `>=3.9,!=3.13.4`, the chosen slot is `3.13`, and its stable version is `3.13.18_p1`
- **THEN** the wheel of that release is packed

#### Scenario: Backend stops at the previous version

- **WHEN** the newest final release of a backend has `requires-python` `<=3.13` and the stable version of the chosen slot is `3.13.18_p1`
- **THEN** an older release that admits `3.13.18` is packed instead
