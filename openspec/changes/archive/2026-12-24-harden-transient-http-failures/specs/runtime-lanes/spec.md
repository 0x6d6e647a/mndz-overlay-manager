# Spec Delta

## ADDED Requirements

### Requirement: A failed requirement fetch fails the plan

When a file that states a candidate's runtime requirement cannot be fetched for any reason other than HTTP 404, planning for that package SHALL fail with the fetch error. The program SHALL NOT select an older version instead, and SHALL NOT add, change or prune that package's ebuilds in that run. This applies to every `DepsAndAssets` ecosystem: Go, Npm, Bun, Cargo, Sbcl, Uv and Pdm. HTTP 404 follows the ecosystem's rule for a missing file.

#### Scenario: The newest version's file fails to load

- **WHEN** the overlay has `dev-util/beads` 1.0.4 and 1.4.2, the `go.mod` of 1.4.2 cannot be fetched because of HTTP 503, and the `go.mod` of 1.0.4 can
- **THEN** `update` fails `dev-util/beads` with an error that names HTTP 503 and the URL
- **AND** both ebuilds remain in the overlay

#### Scenario: A fallback file fails to load

- **WHEN** a `pdm.lock` or `uv.lock` states no `requires-python` and `pyproject.toml` cannot be fetched because of HTTP 503
- **THEN** planning fails with that fetch error, not with a message that no candidate satisfies a runtime ceiling

#### Scenario: Other packages continue

- **WHEN** one package's plan fails because of a fetch error
- **THEN** the other selected packages are still planned and applied

#### Scenario: A failed plan is not reused

- **WHEN** a package's plan failed because of a fetch error and the command is run again
- **THEN** the program plans that package again instead of using a cached result
