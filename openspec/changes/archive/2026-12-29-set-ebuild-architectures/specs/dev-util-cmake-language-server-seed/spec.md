# Spec Delta

## MODIFIED Requirements

### Requirement: KEYWORDS follow the chosen Python slot

`KEYWORDS` SHALL be the tilde form of the architectures that `ebuild-architectures` leaves of those that the chosen Python slot keywords. They SHALL NOT include a bare arch token or `-*`.

#### Scenario: Tilde keywords

- **WHEN** `dev-python/pdm` names only `amd64` and `arm64`
- **THEN** `KEYWORDS` is `~amd64 ~arm64`
- **AND** `KEYWORDS` does not include bare `amd64` or `-*`
