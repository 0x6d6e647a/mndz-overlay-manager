# Spec Delta

## ADDED Requirements

### Requirement: Uv build requirements are read as TOML

The packer SHALL read `build-system.requires` from the `pyproject.toml` of a packed distribution by the rules of TOML, whatever form the table has. A `pyproject.toml` that is not valid TOML, or whose build-system table has no list of strings under `requires`, SHALL fail packing with an error that names the distribution. Only a distribution without that table SHALL contribute `setuptools` and `wheel`.

#### Scenario: Header with spaces

- **WHEN** a packed distribution has the header `[ build-system ]` and requires `hatchling`
- **THEN** the deps tarball contains an sdist of `hatchling`
- **AND** `setuptools` is not added for that distribution

#### Scenario: Table name inside a text

- **WHEN** the description of a packed distribution is a multi-line string that contains the line `[build-system]`, and its real table requires `flit_core`
- **THEN** the deps tarball contains an sdist of `flit_core`

#### Scenario: Broken file

- **WHEN** the `pyproject.toml` of a packed distribution is not valid TOML
- **THEN** packing fails with an error that names the distribution

### Requirement: Lines of the installed list are read whole

Each line that the frozen install reports SHALL give exactly one distribution or an error that quotes the line. A name or version with other text around it SHALL be an error.

#### Scenario: Text after the version

- **WHEN** the installed list has the line `a==1 # note`
- **THEN** packing fails with an error that quotes that line
