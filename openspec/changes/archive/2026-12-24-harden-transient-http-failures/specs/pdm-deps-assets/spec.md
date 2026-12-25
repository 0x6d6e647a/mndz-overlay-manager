# Spec Delta

## MODIFIED Requirements

### Requirement: Planning does not execute pdm

Planning a `DepsAndAssets Pdm` candidate SHALL read `requires-python` from the lock or, when the lock omits it, from `pyproject.toml`. Planning SHALL NOT execute `pdm`. An unreadable specifier SHALL record no slot for that candidate. A `pyproject.toml` that could not be fetched for a reason other than HTTP 404 SHALL fail the plan as specified by `runtime-lanes`.

#### Scenario: Outdated does not run pdm

- **WHEN** `outdated` plans a `DepsAndAssets Pdm` package
- **THEN** the check does not execute `pdm`
- **AND** the recorded slot comes from `requires-python` and the Python slot inventory

#### Scenario: Unreadable specifier

- **WHEN** a candidate's `requires-python` is missing or unrecognized
- **THEN** that candidate records no slot and is not selected for a lane

#### Scenario: pyproject.toml fails to load

- **WHEN** the `pdm.lock` of `dev-util/cmake-language-server` states no `requires-python` and fetching `pyproject.toml` fails with HTTP 503
- **THEN** the plan fails with that error
