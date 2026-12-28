# http-request-resilience Specification

## Purpose

Keep a short outage at a remote host from failing package work, bound how long the program waits for such a host, and make clear when a failure came from the host.

## Requirements

### Requirement: Failed reads are retried

When an HTTP GET or HEAD request that the program itself makes gets a 5xx response, no response, or a connection that fails or breaks, the program SHALL send it again, up to 6 attempts in all. It SHALL wait 0.5, 1, 2, 4 and 8 seconds before the successive new attempts. This SHALL apply to every host. Any other response SHALL be final. Requests made by programs it runs, such as `git` or `aria2c`, are not covered.

#### Scenario: A short outage is bridged

- **WHEN** `raw.githubusercontent.com` answers a `Cargo.toml` request with HTTP 503 twice and then with the file
- **THEN** the package is planned from that file and no failure is reported for it

#### Scenario: The outage outlasts the retries

- **WHEN** a host answers all 6 attempts with HTTP 503
- **THEN** the request fails and no seventh attempt is made

#### Scenario: Refusals are final

- **WHEN** a host answers with HTTP 401, 403, 404 or 429
- **THEN** the program does not send that request again

#### Scenario: The connection breaks during the body

- **WHEN** the connection breaks after part of the response body was received
- **THEN** the program requests the whole file again and never uses the partial body

### Requirement: Retrying is limited in time

The program SHALL NOT start a new attempt of a request more than 60 seconds after that request's first attempt started. An attempt that is already running SHALL NOT be cut off by this limit.

#### Scenario: A host accepts connections but never answers

- **WHEN** a host accepts a connection and sends no response, and each attempt ends after 30 seconds without one
- **THEN** the request fails after 2 attempts, about 1 minute after it started

#### Scenario: A large download passes the limit

- **WHEN** the first attempt of a download is still receiving data after 60 seconds
- **THEN** the download continues

### Requirement: Writes are not repeated by the read rule

The program SHALL NOT apply the read retries to requests that change remote state. Recovery of release creation and asset uploads SHALL follow `assets-publish`.

#### Scenario: Release creation gets a server error

- **WHEN** the request that creates a release gets HTTP 502
- **THEN** the program does not send the same creation request again

### Requirement: Stopping the command ends a retry at once

When the operator stops the command while a request is running or waiting for its next attempt, the program SHALL NOT start another attempt of that request and SHALL NOT report the stop as a failure of the host.

#### Scenario: Ctrl-C during a wait

- **WHEN** the operator presses Ctrl-C while a request waits 8 seconds for its next attempt
- **THEN** the wait ends at once and no further attempt is made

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

### Requirement: Failing hosts are summarized

After their package results, `outdated`, `update` and `rebuild` SHALL log one warning for each host to which a GET or HEAD request ran out of attempts. It SHALL name the host, the number of failed attempts to it in this run, the last kind of failure, and how many packages failed because of it. A host whose requests all succeeded in the end SHALL NOT be listed. The warning SHALL NOT change standard output or the exit status.

#### Scenario: An outage fails several packages

- **WHEN** `update` fails 5 packages because their files on `raw.githubusercontent.com` got HTTP 503 on every attempt
- **THEN** one warning after the package results names `raw.githubusercontent.com`, the number of failed attempts, HTTP 503 and 5 packages

#### Scenario: Every request recovered

- **WHEN** some requests to a host needed a second attempt and all of them succeeded
- **THEN** no warning names that host

#### Scenario: Unrelated failures are not counted

- **WHEN** one package fails because of a host and another fails its smoke gate
- **THEN** the warning for that host counts 1 package
