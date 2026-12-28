# Spec Delta

## MODIFIED Requirements

### Requirement: Request failures are one line

The message for a failed HTTP request SHALL be one line that gives the HTTP status or the kind of failure and the URL without its query string. When more than one attempt was made, it SHALL give the number of attempts. For a file read from an upstream repository, it SHALL also name the tag of the version. It SHALL NOT contain request headers. For `api.github.com` it SHALL keep the fields that `github-api-resilience` requires.

#### Scenario: Retries ran out

- **WHEN** a `Cargo.toml` request for `designcraft` 0.23.0 fails with HTTP 503 on all 6 attempts
- **THEN** the error for `app-office/designcraft` names HTTP 503, the URL, 6 attempts and the tag `v0.23.0`

#### Scenario: The URL does not show the version

- **WHEN** a file is requested by commit from `api.github.com` or `raw.githubusercontent.com` and the request fails
- **THEN** the error names the tag, so that the operator can tell which version failed

#### Scenario: An upload gets no reply

- **WHEN** a release asset upload fails because no reply arrived in time
- **THEN** the error is one line that names the upload URL and says that no reply arrived in time
